// 0.2.8 真实自查：走 App 的真实发送路径（ChatApiService.sendMessageStream → _sendOnce →
// sendClaudeStream → buildBody / aip_claude_mimicry / RequestHistoryContext.prepare / recoverOverflow
// → DioHttpClient → 网络总闸），请求经本机回环 HTTP 服务（AipHttpOverrides +
// AipNetworkGuard.debugGatewayConnector 把发往 claude-gpt.cc 的连接改接到本机，不发任何真实请求）。
// 抓到的原始请求头/请求体送进 sub2api 0.2.30 请求格式检查规则的 Dart 版
// （test/aip/support/s2a_claude_code_validator.dart）逐项核对，并与 App 里 OAuth 路径
// 的 Claude Code 请求结构（claudeOAuthHeaders + encodeClaudeOAuthRequest）逐项对比。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_claude_identity.dart';
import 'package:Kelivo/aip/aip_claude_mimicry.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/aip_upstream_error.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/models/auto_retry_options.dart';
import 'package:Kelivo/core/models/provider_oauth.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/builtin_tools.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/providers/claude_official.dart';
import 'package:Kelivo/core/services/api/request_history_context.dart';
import 'package:Kelivo/core/services/api/request_image_context.dart';
import 'package:Kelivo/core/services/auth/claude_oauth_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';
import 'support/s2a_claude_code_validator.dart';

class _WireRequest {
  _WireRequest(this.method, this.path, this.headers, this.text);
  final String method;
  final String path;
  final Map<String, String> headers; // 小写键
  final String text;

  Map<String, dynamic> get json =>
      (jsonDecode(text) as Map).cast<String, dynamic>();

  bool get accepted =>
      s2aClaudeCodeValidate(path: path, headers: headers, body: json);

  S2AParsedUserId? get parsedUserId {
    final metadata = json['metadata'];
    if (metadata is! Map) return null;
    final raw = metadata['user_id'];
    return raw is String ? s2aParseMetadataUserId(raw) : null;
  }

  List<Map> get billingBlocks {
    final system = json['system'];
    if (system is! List) return const [];
    return system
        .whereType<Map>()
        .where(
          (e) =>
              e['text'] is String &&
              (e['text'] as String).startsWith('x-anthropic-billing-header'),
        )
        .toList();
  }
}

class _Reply {
  _Reply(this.status, this.body, [this.contentType = 'application/json']);
  factory _Reply.json(String body, [int status = 200]) =>
      _Reply(status, body);
  final int status;
  final String body;
  final String contentType;
}

const _okJson =
    '{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-5",'
    '"content":[{"type":"text","text":"好"}],"stop_reason":"end_turn",'
    '"usage":{"input_tokens":1,"output_tokens":1}}';

String _sseOk(String text) {
  final events = <Map<String, dynamic>>[
    {
      'type': 'message_start',
      'message': {
        'id': 'msg_1',
        'type': 'message',
        'role': 'assistant',
        'model': 'claude-opus-5-5',
        'content': <dynamic>[],
        'stop_reason': null,
        'usage': {'input_tokens': 1, 'output_tokens': 0},
      },
    },
    {
      'type': 'content_block_start',
      'index': 0,
      'content_block': {'type': 'text', 'text': ''},
    },
    {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': text},
    },
    {'type': 'content_block_stop', 'index': 0},
    {
      'type': 'message_delta',
      'delta': {'stop_reason': 'end_turn'},
      'usage': {'output_tokens': 1},
    },
    {'type': 'message_stop'},
  ];
  return events.map((e) => 'event: ${e['type']}\ndata: ${jsonEncode(e)}\n\n').join();
}

const _toolUseJson =
    '{"id":"msg_2","type":"message","role":"assistant","model":"claude-opus-5-5",'
    '"content":[{"type":"tool_use","id":"toolu_1","name":"write","input":{"value":"x"}}],'
    '"stop_reason":"tool_use","usage":{"input_tokens":1,"output_tokens":1}}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;
  late AipSession session;
  late SettingsProvider settings;
  late BusinessTestHarness harness;
  late HttpServer server;
  late List<_WireRequest> seen;
  late FutureOr<_Reply> Function(_WireRequest req, int index) responder;
  HttpOverrides? previousOverrides;

  Future<void> startGateway() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final raw = await req.fold<BytesBuilder>(
        BytesBuilder(copy: false),
        (b, chunk) => b..add(chunk),
      );
      final text = utf8.decode(raw.takeBytes());
      final headers = <String, String>{};
      req.headers.forEach((k, v) => headers[k.toLowerCase()] = v.join(','));
      final captured = _WireRequest(req.method, req.uri.path, headers, text);
      seen.add(captured);
      final reply = await responder(captured, seen.length - 1);
      final res = req.response;
      res.statusCode = reply.status;
      res.headers.contentType = ContentType.parse(reply.contentType);
      res.add(utf8.encode(reply.body));
      await res.close();
    });
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = AipHttpOverrides();
    AipNetworkGuard.debugGatewayConnector = (url) =>
        Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
  }

  Future<void> loginWithAccount() async {
    session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
      deviceModel: () async => 'Pixel 9',
    );
    AipSession.instance = session;
    await session.login(gw.email, gw.password);
    harness = await createBusinessTestHarness();
    settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    await AipProviderSync.refresh(settings);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AipClaudeIdentity.instance.debugReset();
    await AipClaudeIdentity.instance.load();
    gw = FakeGateway();
    gw.groups.add({
      'id': 3,
      'name': 'Claude-2',
      'platform': 'anthropic',
      'status': 'active',
    });
    seen = [];
    responder = (_, _) => _Reply.json(_okJson);
    await startGateway();
    await loginWithAccount();
  });

  tearDown(() async {
    AipUpstreamErrors.debugBusyRetry = null;
    AipNetworkGuard.debugGatewayConnector = null;
    HttpOverrides.global = previousOverrides;
    try {
      await server.close(force: true);
    } catch (_) {}
    AipSession.instance = AipSession();
    AipClaudeIdentity.instance.debugReset();
    settings.dispose();
    await harness.close();
  });

  ProviderConfig claudeConfig({Map<String, dynamic>? modelOverrides}) {
    final config = settings.getProviderConfig('Claude');
    return modelOverrides == null
        ? config
        : config.copyWith(modelOverrides: {...config.modelOverrides, ...modelOverrides});
  }

  Future<void> send({
    required String conversationId,
    required List<Map<String, dynamic>> messages,
    bool stream = false,
    List<Map<String, dynamic>>? tools,
    Future<Object?> Function(String, Map<String, dynamic>, {String? toolCallId})?
    onToolCall,
    Map<String, dynamic>? extraBody,
    List<String>? userImagePaths,
    RequestHistoryContext? historyContext,
    ProviderConfig? config,
  }) async {
    await ChatApiService.sendMessageStream(
      config: config ?? claudeConfig(),
      modelId: 'claude-opus-5-5',
      messages: messages,
      conversationId: conversationId,
      stream: stream,
      tools: tools,
      onToolCall: onToolCall,
      extraBody: extraBody,
      userImagePaths: userImagePaths,
      historyContext: historyContext,
    ).drain<void>();
  }

  test('新对话首条（流式，真实线上路径）：格式齐全；计费块、metadata、头齐全', () async {
    responder = (_, _) => _Reply(200, _sseOk('好'), 'text/event-stream');
    await send(
      conversationId: 'conv-new',
      stream: true,
      messages: [
        {'role': 'system', 'content': '你是一个有帮助的助手。'},
        {'role': 'user', 'content': '你好'},
      ],
    );
    expect(seen, hasLength(1));
    final req = seen.single;
    expect(req.method, 'POST');
    expect(req.path, '/v1/messages');
    expect(req.headers['user-agent'], 'claude-cli/$claudeCodeVersion (external, cli)');
    expect(req.headers['x-app'], 'cli');
    expect(req.headers['anthropic-beta'], contains('claude-code-20250219'));
    expect(req.headers['anthropic-version'], '2023-06-01');
    expect(req.headers['x-api-key'], session.keyFor(AipApp.claude));
    expect(req.accepted, isTrue);
    final body = req.json;
    expect(body['stream'], isTrue);
    final system = (body['system'] as List).cast<Map>();
    expect(system, hasLength(2));
    expect(
      system[0]['text'],
      'x-anthropic-billing-header: cc_version=$claudeCodeVersion.'
      '${aipBillingFingerprint('你好', claudeCodeVersion)}; cc_entrypoint=cli;',
    );
    expect(system[1]['text'], '你是一个有帮助的助手。');
    final parsed = req.parsedUserId!;
    expect(parsed.deviceId, AipClaudeIdentity.instance.deviceId);
    expect(parsed.sessionId, AipClaudeIdentity.instance.sessionIdFor('conv-new'));
  });

  test('多轮续写：同一对话 session_id/device_id/计费块不变；两个对话互不相同', () async {
    await send(
      conversationId: 'conv-a',
      messages: [
        {'role': 'user', 'content': '第一句'},
      ],
    );
    await send(
      conversationId: 'conv-a',
      messages: [
        {'role': 'user', 'content': '第一句'},
        {'role': 'assistant', 'content': '好'},
        {'role': 'user', 'content': '第二句'},
      ],
    );
    await send(
      conversationId: 'conv-b',
      messages: [
        {'role': 'user', 'content': '第一句'},
      ],
    );
    expect(seen, hasLength(3));
    final a1 = seen[0], a2 = seen[1], b = seen[2];
    expect(seen.every((r) => r.accepted), isTrue);
    expect(a2.parsedUserId!.sessionId, a1.parsedUserId!.sessionId);
    expect(a2.parsedUserId!.deviceId, a1.parsedUserId!.deviceId);
    expect(b.parsedUserId!.sessionId, isNot(a1.parsedUserId!.sessionId));
    expect(b.parsedUserId!.deviceId, a1.parsedUserId!.deviceId);
    // 首条用户消息没变 → 计费指纹不变
    expect(a2.billingBlocks.single['text'], a1.billingBlocks.single['text']);
    expect(a2.billingBlocks, hasLength(1));
  });

  test('自动压缩后（RequestHistoryContext.prepare 换掉历史）：符合格式，计费块保留、压缩内容生效', () async {
    final history = RequestHistoryContext(
      currentUserId: 'current',
      targetMessageId: 'answer',
      isCancelled: () => false,
      beforeRequest: (body, project, overflow) async {
        expect(overflow, isFalse);
        return [
          {'role': 'system', 'content': 'CURRENT_RULES'},
          {
            'role': 'user',
            'content': 'HISTORY_SUMMARY',
            imageContextOwnerKey: 'context-summary:summary',
          },
          {
            'role': 'user',
            'content': 'CURRENT_QUESTION',
            imageContextOwnerKey: 'current',
          },
        ];
      },
    );
    await send(
      conversationId: 'conv-compress',
      historyContext: history,
      messages: [
        {'role': 'system', 'content': 'OLD_RULES'},
        {'role': 'user', 'content': 'OLD_FACTS', imageContextOwnerKey: 'old'},
        {'role': 'assistant', 'content': 'OLD_ANSWER', imageContextOwnerKey: 'old-a'},
        {
          'role': 'user',
          'content': 'CURRENT_QUESTION',
          imageContextOwnerKey: 'current',
        },
      ],
    );
    expect(seen, hasLength(1));
    final req = seen.single;
    expect(req.accepted, isTrue);
    final system = (req.json['system'] as List).cast<Map>();
    expect(system, hasLength(2));
    expect(system[0]['text'], startsWith('x-anthropic-billing-header'));
    expect(system[1]['text'], 'CURRENT_RULES');
    final encoded = req.text;
    expect(encoded, contains('HISTORY_SUMMARY'));
    expect(encoded, isNot(contains('OLD_FACTS')));
    expect(encoded, isNot(contains('OLD_RULES')));
    expect(req.billingBlocks, hasLength(1));
  });

  test('overflow 重试后（真实 recoverOverflow）：重发压缩版，计费块原样保留且不重复', () async {
    responder = (req, index) {
      if (index == 0) {
        return _Reply.json(
          '{"type":"error","error":{"type":"invalid_request_error",'
          '"message":"prompt is too long: 210000 tokens > 200000 maximum"}}',
          400,
        );
      }
      return _Reply.json(_okJson);
    };
    var overflowCalls = 0;
    final history = RequestHistoryContext(
      currentUserId: 'current',
      targetMessageId: 'answer',
      isCancelled: () => false,
      beforeRequest: (body, project, overflow) async {
        if (!overflow) return null;
        overflowCalls++;
        return [
          {'role': 'system', 'content': 'CURRENT_RULES'},
          {
            'role': 'user',
            'content': 'HISTORY_SUMMARY',
            imageContextOwnerKey: 'context-summary:summary',
          },
          {
            'role': 'user',
            'content': 'CURRENT_QUESTION',
            imageContextOwnerKey: 'current',
          },
        ];
      },
    );
    await send(
      conversationId: 'conv-overflow',
      historyContext: history,
      messages: [
        {'role': 'system', 'content': 'OLD_RULES'},
        {'role': 'user', 'content': 'OLD_FACTS', imageContextOwnerKey: 'old'},
        {
          'role': 'user',
          'content': 'CURRENT_QUESTION',
          imageContextOwnerKey: 'current',
        },
      ],
    );
    expect(overflowCalls, 1);
    expect(seen, hasLength(2));
    final first = seen[0], retry = seen[1];
    expect(first.accepted, isTrue);
    expect(retry.accepted, isTrue);
    expect(jsonEncode(first.json), contains('OLD_FACTS'));
    expect(jsonEncode(retry.json), isNot(contains('OLD_FACTS')));
    expect(retry.billingBlocks, hasLength(1));
    expect(retry.billingBlocks.single['text'], first.billingBlocks.single['text']);
    final retrySystem = (retry.json['system'] as List).cast<Map>();
    expect(retrySystem, hasLength(2));
    expect(retrySystem[1]['text'], 'CURRENT_RULES');
    expect(retry.parsedUserId!.sessionId, first.parsedUserId!.sessionId);
  });

  test('开关关闭：请求等同 0.2.5（不带任何 Claude Code 格式内容）；再打开立即恢复且 session_id 不变', () async {
    await send(
      conversationId: 'conv-toggle',
      messages: [
        {'role': 'system', 'content': '你是一个有帮助的助手。'},
        {'role': 'user', 'content': '你好'},
      ],
    );
    final on1 = seen.single;
    expect(on1.accepted, isTrue);

    await AipClaudeIdentity.instance.setEnabled(false);
    await send(
      conversationId: 'conv-toggle',
      messages: [
        {'role': 'system', 'content': '你是一个有帮助的助手。'},
        {'role': 'user', 'content': '你好'},
      ],
    );
    final off = seen[1];
    expect(off.accepted, isFalse);
    expect(off.headers.containsKey('x-app'), isFalse);
    expect(off.headers.containsKey('anthropic-beta'), isFalse);
    // 0.2.5 时由 App 自己加的头就这几项（其余是传输层自动加的）
    const transportOnly = {
      'host',
      'content-length',
      'accept-encoding',
      'connection',
      'user-agent', // Dart 默认 User-Agent（0.2.5 没有自定义 UA）
    };
    final appHeaders = off.headers.keys
        .where((k) => !transportOnly.contains(k))
        .toSet();
    expect(appHeaders, {
      'x-api-key',
      'authorization',
      'anthropic-version',
      'content-type',
      'accept',
    });
    expect(off.headers['user-agent'], isNot(startsWith('claude-cli/')));
    expect(off.json['system'], '你是一个有帮助的助手。');
    expect(off.json.containsKey('metadata'), isFalse);

    await AipClaudeIdentity.instance.setEnabled(true);
    await send(
      conversationId: 'conv-toggle',
      messages: [
        {'role': 'system', 'content': '你是一个有帮助的助手。'},
        {'role': 'user', 'content': '你好'},
      ],
    );
    final on2 = seen[2];
    expect(on2.accepted, isTrue);
    expect(on2.parsedUserId!.sessionId, on1.parsedUserId!.sessionId);
    expect(on2.billingBlocks.single['text'], on1.billingBlocks.single['text']);
  });

  test('分组切换后：用新分组密钥继续同一对话，session_id/计费块不变，照样符合格式', () async {
    await send(
      conversationId: 'conv-group',
      messages: [
        {'role': 'user', 'content': '你好'},
      ],
    );
    final before = seen.single;
    final oldKey = before.headers['x-api-key'];
    expect(before.accepted, isTrue);

    final target = (await session.loadGroups())![AipApp.claude]!.options
        .firstWhere((g) => g.id == 3);
    // 平台不允许改密钥分组 → 只能新建一把再删旧的，这是密钥会变的那条路径
    gw.rejectKeyUpdate = true;
    await session.setGroup(AipApp.claude, target);
    final newKey = settings.getProviderConfig('Claude').apiKey;
    expect(newKey, isNot(oldKey));
    expect(newKey, session.keyFor(AipApp.claude));
    final groupsAfter = (await session.loadGroups())![AipApp.claude]!;
    expect(groupsAfter.currentId, 3);

    await send(
      conversationId: 'conv-group',
      messages: [
        {'role': 'user', 'content': '你好'},
      ],
    );
    final after = seen[1];
    expect(after.headers['x-api-key'], newKey);
    expect(after.accepted, isTrue);
    expect(after.parsedUserId!.sessionId, before.parsedUserId!.sessionId);
    expect(after.parsedUserId!.deviceId, before.parsedUserId!.deviceId);
    expect(after.billingBlocks.single['text'], before.billingBlocks.single['text']);
  });

  test('带图片消息：图片块在、计费块在首块、符合格式', () async {
    final dir = Directory.systemTemp.createTempSync('aip-real-check-');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final image = img.Image(width: 16, height: 16);
    img.fill(image, color: img.ColorRgb8(200, 30, 30));
    final path = '${dir.path}/dot.png';
    File(path).writeAsBytesSync(img.encodePng(image));

    await send(
      conversationId: 'conv-image',
      userImagePaths: [path],
      messages: [
        {'role': 'user', 'content': '这是什么颜色？'},
      ],
    );
    expect(seen, hasLength(1));
    final req = seen.single;
    expect(req.accepted, isTrue);
    final content = ((req.json['messages'] as List).last as Map)['content'];
    expect(content, isA<List>());
    final types = (content as List).whereType<Map>().map((b) => b['type']).toList();
    expect(types, contains('image'));
    expect(types, contains('text'));
    final imageBlock = content.whereType<Map>().firstWhere((b) => b['type'] == 'image');
    expect((imageBlock['source'] as Map)['type'], 'base64');
    final system = (req.json['system'] as List).cast<Map>();
    expect(system.first['text'], startsWith('x-anthropic-billing-header'));
  });

  test('带工具调用的多轮：每一轮都符合格式，计费块每轮只一份、指纹不变，session_id 不变', () async {
    var toolsRun = 0;
    responder = (_, index) =>
        _Reply.json(index == 0 ? _toolUseJson : _okJson);
    final tools = [
      {
        'type': 'function',
        'function': {
          'name': 'write',
          'description': '写一个值',
          'parameters': {
            'type': 'object',
            'properties': {
              'value': {'type': 'string'},
            },
          },
        },
      },
    ];
    await send(
      conversationId: 'conv-tools',
      tools: tools,
      onToolCall: (name, args, {toolCallId}) async {
        toolsRun++;
        return 'SIDE_EFFECT_DONE';
      },
      messages: [
        {'role': 'user', 'content': '帮我写一下'},
      ],
    );
    expect(toolsRun, 1);
    expect(seen, hasLength(2));
    for (final req in seen) {
      expect(req.accepted, isTrue);
      expect(req.billingBlocks, hasLength(1));
      expect((req.json['tools'] as List), isNotEmpty);
      expect(req.json['tool_choice'], {'type': 'auto'});
    }
    expect(seen[1].billingBlocks.single['text'], seen[0].billingBlocks.single['text']);
    expect(seen[1].parsedUserId!.sessionId, seen[0].parsedUserId!.sessionId);
    expect(seen[1].text, contains('SIDE_EFFECT_DONE'));
    expect(seen[1].text, contains('tool_result'));
  });

  test('带系统工具（内置联网搜索）：工具声明随请求发出，符合格式', () async {
    final config = claudeConfig(
      modelOverrides: {
        'claude-opus-5-5': {
          'builtInTools': [BuiltInToolNames.search],
        },
      },
    );
    await send(
      conversationId: 'conv-builtin',
      config: config,
      messages: [
        {'role': 'user', 'content': '搜一下今天的新闻'},
      ],
    );
    expect(seen, hasLength(1));
    final req = seen.single;
    expect(req.accepted, isTrue);
    final tools = (req.json['tools'] as List).cast<Map>();
    expect(
      tools.any((t) => (t['type'] ?? '').toString().startsWith('web_search')),
      isTrue,
      reason: 'tools=${jsonEncode(tools)}',
    );
    expect(req.billingBlocks, hasLength(1));
  });

  test('长 system：原文完整保留在计费块后面，符合格式', () async {
    final longSystem = List.generate(
      800,
      (i) => '第 $i 条规则：回答要准确、简洁，使用简体中文。',
    ).join('\n');
    expect(longSystem.length, greaterThan(20000));
    await send(
      conversationId: 'conv-long-system',
      messages: [
        {'role': 'system', 'content': longSystem},
        {'role': 'user', 'content': '你好'},
      ],
    );
    final req = seen.single;
    expect(req.accepted, isTrue);
    final system = (req.json['system'] as List).cast<Map>();
    expect(system, hasLength(2));
    expect(system[0]['text'], startsWith('x-anthropic-billing-header'));
    expect(system[1]['text'], longSystem);
  });

  test('已有计费块（自定义 system 数组）：不重复、原样保留、符合格式', () async {
    const customBilling =
        'x-anthropic-billing-header: cc_version=2.1.300.abc; cc_entrypoint=cli;';
    await send(
      conversationId: 'conv-existing',
      extraBody: {
        'system': [
          {'type': 'text', 'text': customBilling},
          {'type': 'text', 'text': '自定义 system'},
        ],
      },
      messages: [
        {'role': 'user', 'content': '你好'},
      ],
    );
    final req = seen.single;
    expect(req.accepted, isTrue);
    final system = (req.json['system'] as List).cast<Map>();
    expect(system, hasLength(2));
    expect(system[0]['text'], customBilling);
    expect(system[1]['text'], '自定义 system');
  });

  test('并发请求：不同对话 session_id 各自独立，同一对话并发相同，互不串', () async {
    await Future.wait([
      send(
        conversationId: 'conv-par-1',
        messages: [
          {'role': 'user', 'content': '甲'},
        ],
      ),
      send(
        conversationId: 'conv-par-2',
        messages: [
          {'role': 'user', 'content': '乙'},
        ],
      ),
      send(
        conversationId: 'conv-par-1',
        messages: [
          {'role': 'user', 'content': '甲'},
        ],
      ),
    ]);
    expect(seen, hasLength(3));
    expect(seen.every((r) => r.accepted), isTrue);
    final byFirstText = <String, List<_WireRequest>>{};
    for (final req in seen) {
      final firstUser = aipFirstUserText(req.json['messages']);
      byFirstText.putIfAbsent(firstUser, () => []).add(req);
    }
    final jia = byFirstText['甲']!;
    final yi = byFirstText['乙']!;
    expect(jia, hasLength(2));
    expect(yi, hasLength(1));
    expect(jia[0].parsedUserId!.sessionId, jia[1].parsedUserId!.sessionId);
    expect(jia[0].parsedUserId!.sessionId, isNot(yi.single.parsedUserId!.sessionId));
    expect(yi.single.parsedUserId!.deviceId, jia[0].parsedUserId!.deviceId);
    // 各自的计费指纹按各自首条用户消息算
    expect(
      jia[0].billingBlocks.single['text'],
      contains(aipBillingFingerprint('甲', claudeCodeVersion)),
    );
    expect(
      yi.single.billingBlocks.single['text'],
      contains(aipBillingFingerprint('乙', claudeCodeVersion)),
    );
    expect(jia[0].billingBlocks.single['text'], jia[1].billingBlocks.single['text']);
  });

  test('上游繁忙自动重试（真实 retryRound）：重试请求不重复塞计费块，符合格式', () async {
    AipUpstreamErrors.debugBusyRetry = AutoRetryOptions(
      enabled: true,
      maxRetries: 1,
      initialDelayMs: 10,
      multiplier: 1,
      maxDelayMs: 10,
      jitter: false,
      retryOnNetworkError: false,
      retryStatusCodes: const <int>{},
      retryKeywords: const <String>[],
      stopKeywords: const <String>[],
    );
    responder = (_, index) => index == 0
        ? _Reply.json(
            '{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}',
            529,
          )
        : _Reply.json(_okJson);
    await send(
      conversationId: 'conv-busy',
      messages: [
        {'role': 'user', 'content': '你好'},
      ],
    );
    expect(seen, hasLength(2));
    for (final req in seen) {
      expect(req.accepted, isTrue);
      expect(req.billingBlocks, hasLength(1));
    }
    expect(seen[1].billingBlocks.single['text'], seen[0].billingBlocks.single['text']);
    expect(seen[1].parsedUserId!.sessionId, seen[0].parsedUserId!.sessionId);
  });

  test('API 密钥登录路径：照样只按网关+开关补特征，用的是用户自己的密钥，符合格式', () async {
    final key = 'sk-user-0123456789abcdefghijkl';
    gw.keyModels[key] = ['claude-opus-5-5'];
    final keySession = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
      deviceModel: () async => 'Pixel 9',
    );
    await keySession.loginWithKeys([key]);
    AipSession.instance = keySession;
    final keyHarness = await createBusinessTestHarness();
    addTearDown(keyHarness.close);
    final keySettings = SettingsProvider(keyHarness.preferences);
    await keySettings.loaded;
    addTearDown(keySettings.dispose);
    await AipProviderSync.refresh(keySettings);
    expect(keySession.keyMode, isTrue);
    final config = keySettings.getProviderConfig('Claude');
    expect(config.apiKey, key);

    await send(
      conversationId: 'conv-key-mode',
      config: config,
      messages: [
        {'role': 'user', 'content': '你好'},
      ],
    );
    final req = seen.single;
    expect(req.accepted, isTrue);
    expect(req.headers['x-api-key'], key);
    expect(req.headers['authorization'], 'Bearer $key');
    expect(req.parsedUserId!.sessionId, AipClaudeIdentity.instance.sessionIdFor('conv-key-mode'));
  });

  test('本地 mock 与真实发送一致：同一输入经 MockClient 与真实线上路径抓到的头/体相同', () async {
    final messages = [
      {'role': 'system', 'content': '你是一个有帮助的助手。'},
      {'role': 'user', 'content': '你好'},
    ];
    final config = claudeConfig();

    // 1) 真实线上路径（回环服务）
    await send(
      conversationId: 'conv-consistency',
      config: config,
      messages: messages,
    );
    final wire = seen.single;

    // 2) MockClient 直接调 sendClaudeStream（与单测同一方式）
    late Map<String, String> mockHeaders;
    late Map<String, dynamic> mockBody;
    final mockClient = MockClient((request) async {
      mockHeaders = {
        for (final e in request.headers.entries) e.key.toLowerCase(): e.value,
      };
      mockBody = (jsonDecode(request.body) as Map).cast<String, dynamic>();
      return http.Response(_okJson, 200, headers: {'content-type': 'application/json'});
    });
    addTearDown(mockClient.close);
    await sendClaudeStream(
      mockClient,
      config,
      'claude-opus-5-5',
      messages,
      stream: false,
      conversationId: 'conv-consistency',
    ).drain<void>();

    // MockClient 里看到的每个头，真实线上请求里都有同样的值
    for (final entry in mockHeaders.entries) {
      expect(wire.headers[entry.key], entry.value, reason: 'header ${entry.key}');
    }
    expect(mockBody, wire.json);
    expect(mockBody, isNot(contains('_kelivo')));
  });

  test('与 Claude Code CLI 的请求结构逐项对比（OAuth 路径 claudeOAuthHeaders + encodeClaudeOAuthRequest）', () async {
    responder = (_, _) => _Reply(200, _sseOk('好'), 'text/event-stream');
    await send(
      conversationId: 'conv-compare',
      stream: true,
      messages: [
        {'role': 'system', 'content': '你是一个有帮助的助手。'},
        {'role': 'user', 'content': '你好'},
      ],
    );
    final ours = seen.single;

    final creds = ProviderOAuthCredentials(
      accessToken: 'oauth-token',
      refreshToken: 'refresh',
      expiresAt: DateTime.now().add(const Duration(hours: 1)),
      sessionId: 'ref-session',
      deviceId: 'ref-device',
      accountId: 'ref-account',
    );
    final refHeaders = claudeOAuthHeaders(creds);
    final refConfig = ProviderConfig(
      id: 'claude-oauth',
      name: 'claude',
      enabled: true,
      apiKey: '',
      baseUrl: 'https://api.anthropic.com',
      providerType: ProviderKind.claude,
      oauthProvider: OAuthProvider.claude,
      oauthCredentials: creds,
    );
    final refBody = jsonDecode(
      encodeClaudeOAuthRequest(
        {
          'model': 'claude-opus-5-5',
          'max_tokens': 64000,
          'system': '你是一个有帮助的助手。',
          'messages': [
            {'role': 'user', 'content': '你好'},
          ],
          'stream': true,
        },
        refConfig,
        refHeaders,
        'ref-session',
      ),
    ) as Map<String, dynamic>;
    final refHeadersLower = {
      for (final e in refHeaders.entries) e.key.toLowerCase(): e.value,
    };
    final refHeaderKeys = refHeadersLower.keys.toSet();
    const transportOnly = {
      'host',
      'content-length',
      'accept-encoding',
      'connection',
    };
    final ourHeaderKeys = ours.headers.keys
        .where((k) => !transportOnly.contains(k))
        .toSet();
    final ourBodyKeys = ours.json.keys.toSet();
    final refBodyKeys = refBody.keys.toSet();

    final headerOnlyOurs = ourHeaderKeys.difference(refHeaderKeys).toList()..sort();
    final headerOnlyRef = refHeaderKeys.difference(ourHeaderKeys).toList()..sort();
    final bodyOnlyOurs = ourBodyKeys.difference(refBodyKeys).toList()..sort();
    final bodyOnlyRef = refBodyKeys.difference(ourBodyKeys).toList()..sort();

    // 差异清单（写进 REPORT-0.2.8.md 的“真实自查”一节）
    // ignore: avoid_print
    print('CC 对比：仅我方有的头=$headerOnlyOurs');
    // ignore: avoid_print
    print('CC 对比：仅真实 CC 有的头=$headerOnlyRef');
    // ignore: avoid_print
    print('CC 对比：仅我方有的体字段=$bodyOnlyOurs');
    // ignore: avoid_print
    print('CC 对比：仅真实 CC 有的体字段=$bodyOnlyRef');
    // ignore: avoid_print
    print('CC 对比：我方 anthropic-beta=${ours.headers['anthropic-beta']}');
    // ignore: avoid_print
    print('CC 对比：真实 CC anthropic-beta=${refHeaders['anthropic-beta']}');
    // ignore: avoid_print
    print('CC 对比：我方 system=${jsonEncode(ours.json['system'])}');
    // ignore: avoid_print
    print('CC 对比：真实 CC system=${jsonEncode(refBody['system'])}');
    // ignore: avoid_print
    print('CC 对比：我方 metadata=${jsonEncode(ours.json['metadata'])}');
    // ignore: avoid_print
    print('CC 对比：真实 CC metadata=${jsonEncode(refBody['metadata'])}');

    // 共同点：都是 claude-cli UA + x-app cli + anthropic-version + JSON + 计费块在 system 首块
    for (final key in [
      'user-agent',
      'x-app',
      'anthropic-version',
      'content-type',
    ]) {
      expect(ours.headers[key], refHeadersLower[key], reason: key);
    }
    // 鉴权：真实 CC 是 OAuth 的 Bearer 令牌；我方是网关密钥的 Bearer + x-api-key
    expect(ours.headers['authorization'], startsWith('Bearer '));
    expect(refHeadersLower['authorization'], 'Bearer oauth-token');
    expect(
      (ours.json['system'] as List).first,
      containsPair('type', 'text'),
    );
    expect(
      ((ours.json['system'] as List).first as Map)['text'],
      startsWith('x-anthropic-billing-header: cc_version=$claudeCodeVersion.'),
    );
    expect(ours.parsedUserId!.isNew, isTrue);
    expect(ours.parsedUserId!.sessionId, isNotEmpty);

    // 已知差异（有意为之）：我方走 API-key 网关，只带 Claude Code 兼容格式需要的特征
    expect(headerOnlyOurs, containsAll(['x-api-key', 'cache-control']));
    expect(headerOnlyOurs, hasLength(2));
    expect(headerOnlyRef, containsAll(['x-stainless-lang', 'x-stainless-runtime']));
    expect(headerOnlyRef, contains('x-claude-code-session-id'));
    // 体字段：除了 App 自己按用户设置带上的 thinking，没有多余字段
    expect(bodyOnlyOurs, ['thinking']);
    expect(bodyOnlyRef, contains('tools'));
    expect(ours.headers['accept'], 'text/event-stream');
    expect(refHeaders['Accept'], 'application/json');
  });
}
