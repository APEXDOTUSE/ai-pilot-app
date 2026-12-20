// 0.2.6/0.2.7：发往本平台网关（claude-gpt.cc）的 Claude 请求使用 Claude Code 兼容格式：
//   - 请求头 User-Agent: claude-cli/...、x-app: cli、anthropic-beta（含 claude-code-20250219）、
//     anthropic-version；
//   - 请求体 metadata.user_id（JSON：device_id + session_id）；
//   - 请求体 system 数组，含计费归因块（x-anthropic-billing-header … cc_entrypoint=）。
// 这些都在设置开关（AipClaudeIdentity，默认开）控制下，只对发往 claude-gpt.cc 的请求生效；
// 别的服务商、开关关掉时都不加，原有 system 内容完整保留。
import 'dart:convert';

import 'package:Kelivo/aip/aip_claude_identity.dart';
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/providers/claude_official.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/core/services/auth/claude_oauth_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

ProviderConfig _config(String baseUrl) => ProviderConfig(
  id: 'test',
  name: 'test',
  enabled: true,
  apiKey: 'sk-test-key',
  baseUrl: baseUrl,
  providerType: ProviderKind.claude,
);

class _Captured {
  _Captured(this.headers, this.body);
  final Map<String, String> headers;
  final Map<String, dynamic> body;
}

/// 发一条请求，返回服务端收到的请求头和请求体。
Future<_Captured> _sendTo(
  String baseUrl, {
  bool stream = false,
  List<Map<String, dynamic>>? messages,
  Map<String, String>? extraHeaders,
  Map<String, dynamic>? extraBody,
  String? conversationId,
}) async {
  late Map<String, String> headers;
  late Map<String, dynamic> body;
  final client = MockClient((request) async {
    headers = {
      for (final e in request.headers.entries) e.key.toLowerCase(): e.value,
    };
    body = (jsonDecode(request.body) as Map).cast<String, dynamic>();
    final reply = {
      'id': 'msg_1',
      'type': 'message',
      'role': 'assistant',
      'model': 'claude-opus-5-5',
      'content': [
        {'type': 'text', 'text': '好'},
      ],
      'stop_reason': 'end_turn',
      'usage': {'input_tokens': 1, 'output_tokens': 1},
    };
    if (stream) {
      final sse =
          'event: message_start\n'
          'data: ${jsonEncode({
            'type': 'message_start',
            'message': {
              'id': 'msg_1',
              'type': 'message',
              'role': 'assistant',
              'model': 'claude-opus-5-5',
              'content': [],
              'stop_reason': null,
              'usage': {'input_tokens': 1, 'output_tokens': 0},
            },
          })}\n\n'
          'event: message_stop\n'
          'data: {"type":"message_stop"}\n\n';
      return http.Response(
        sse,
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    }
    return http.Response(
      jsonEncode(reply),
      200,
      headers: {'content-type': 'application/json'},
    );
  });
  final streamChunks = sendClaudeStream(
    client,
    _config(baseUrl),
    'claude-opus-5-5',
    messages ??
        [
          {'role': 'user', 'content': '你好'},
        ],
    stream: stream,
    extraHeaders: extraHeaders,
    extraBody: extraBody,
    conversationId: conversationId,
  );
  await for (final StreamChunk _ in streamChunks) {}
  return _Captured(headers, body);
}

Map<String, String> _ids(_Captured captured) =>
    _parseMetadataUserId(
      ((captured.body['metadata'] as Map)['user_id'] as String),
    )!;

/// 对照 sub2api 0.2.30 的 ParseMetadataUserID：返回解析出的 device_id / session_id，
/// 解析不了返回 null。
Map<String, String>? _parseMetadataUserId(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.startsWith('{')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) return null;
      final device = decoded['device_id'];
      final session = decoded['session_id'];
      if (device is! String || device.isEmpty) return null;
      if (session is! String || session.isEmpty) return null;
      return {'device_id': device, 'session_id': session};
    } catch (_) {
      return null;
    }
  }
  final match = RegExp(
    r'^user_([a-fA-F0-9]{64})_account_([a-fA-F0-9-]*)_session_([a-fA-F0-9-]{36})$',
  ).firstMatch(trimmed);
  if (match == null) return null;
  return {'device_id': match.group(1)!, 'session_id': match.group(3)!};
}

/// 对照 sub2api 0.2.30 的请求格式检查规则（/v1/messages 部分），
/// 逐项核对请求头和请求体；全部满足才算 Claude Code 兼容格式。
bool _isClaudeCodeRequest(_Captured captured) {
  final headers = captured.headers;
  final body = captured.body;
  // Step 1: User-Agent 必须是 claude-cli/x.y.z
  if (!RegExp(
    r'^claude-cli/\d+\.\d+\.\d+',
    caseSensitive: false,
  ).hasMatch(headers['user-agent'] ?? '')) {
    return false;
  }
  // 4.1 system 必须是数组，且有计费归因块（前缀 + cc_entrypoint=）或 Claude Code 系统提示词
  final system = body['system'];
  if (system is! List) return false;
  var hasSystem = false;
  for (final entry in system) {
    if (entry is! Map) continue;
    final text = entry['text'];
    if (text is! String || text.isEmpty) continue;
    if (text.startsWith('x-anthropic-billing-header') &&
        text.contains('cc_entrypoint=')) {
      hasSystem = true;
      break;
    }
    if (text == "You are Claude Code, Anthropic's official CLI for Claude.") {
      hasSystem = true;
      break;
    }
  }
  if (!hasSystem) return false;
  // 4.2 这些头值不为空即可
  if ((headers['x-app'] ?? '').isEmpty) return false;
  if ((headers['anthropic-beta'] ?? '').isEmpty) return false;
  if ((headers['anthropic-version'] ?? '').isEmpty) return false;
  // 4.3 metadata.user_id 必须是能解析的字符串
  final metadata = body['metadata'];
  if (metadata is! Map) return false;
  final userId = metadata['user_id'];
  if (userId is! String || userId.isEmpty) return false;
  return _parseMetadataUserId(userId) != null;
}

List<String> _betaTokens(Map<String, String> headers) => (headers['anthropic-beta'] ?? '')
    .split(',')
    .map((t) => t.trim())
    .where((t) => t.isNotEmpty)
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AipClaudeIdentity.instance.debugReset();
    await AipClaudeIdentity.instance.load();
  });

  tearDown(() => AipClaudeIdentity.instance.debugReset());

  group('开关开着（默认）', () {
    test('发往本平台网关的请求带全套 Claude Code 兼容格式', () async {
      final captured = await _sendTo(AipConfig.apiBase);
      final headers = captured.headers;
      final body = captured.body;

      expect(
        headers['user-agent'],
        'claude-cli/$claudeCodeVersion (external, cli)',
      );
      expect(headers['x-app'], 'cli');
      expect(_betaTokens(headers), contains('claude-code-20250219'));
      expect(headers['anthropic-version'], '2023-06-01');
      // 原来就有的头照旧
      expect(headers['x-api-key'], 'sk-test-key');

      // system：数组，首块是计费归因块
      final system = body['system'] as List;
      expect(system, hasLength(1));
      final billing = (system.first as Map)['text'] as String;
      expect(
        billing,
        matches(
          RegExp(
            r'^x-anthropic-billing-header: cc_version='
            '${RegExp.escape(claudeCodeVersion)}'
            r'\.[0-9a-f]{3}; cc_entrypoint=cli;$',
          ),
        ),
      );
      expect((system.first as Map)['type'], 'text');

      // metadata.user_id：JSON 新格式，device_id 64 位 hex、session_id 是 UUID
      final metadata = body['metadata'] as Map;
      final parsed = _parseMetadataUserId(metadata['user_id'] as String)!;
      expect(parsed['device_id'], matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(
        parsed['session_id'],
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
      final decoded = jsonDecode(metadata['user_id'] as String) as Map;
      expect(decoded.keys, containsAll(['device_id', 'account_uuid', 'session_id']));
      expect(decoded['account_uuid'], '');

      expect(_isClaudeCodeRequest(captured), isTrue);
    });

    test('流式请求同样带全套特征', () async {
      final captured = await _sendTo(AipConfig.apiBase, stream: true);
      expect(captured.body['stream'], isTrue);
      expect(_betaTokens(captured.headers), contains('claude-code-20250219'));
      expect(captured.body['system'], isA<List>());
      expect(_isClaudeCodeRequest(captured), isTrue);
    });

    test('原有的 system 内容完整保留在计费块后面', () async {
      final captured = await _sendTo(
        AipConfig.apiBase,
        messages: [
          {'role': 'system', 'content': '你是一个有帮助的助手。'},
          {'role': 'system', 'content': '回答要简洁。'},
          {'role': 'user', 'content': '你好'},
        ],
      );
      final system = (captured.body['system'] as List).cast<Map>();
      expect(system, hasLength(2));
      expect(
        system[0]['text'],
        startsWith('x-anthropic-billing-header: cc_version='),
      );
      expect(system[1]['type'], 'text');
      expect(system[1]['text'], '你是一个有帮助的助手。\n\n回答要简洁。');
      expect(_isClaudeCodeRequest(captured), isTrue);
    });

    test('请求体里已有带计费块的 system 数组时不再补、内容不动', () async {
      final existing = [
        {
          'type': 'text',
          'text':
              'x-anthropic-billing-header: cc_version=$claudeCodeVersion.abc; cc_entrypoint=cli;',
        },
        {'type': 'text', 'text': '自定义 system'},
      ];
      final captured = await _sendTo(
        AipConfig.apiBase,
        extraBody: {'system': existing},
      );
      final system = (captured.body['system'] as List).cast<Map>();
      expect(system, hasLength(2));
      expect(system[0]['text'], existing[0]['text']);
      expect(system[1]['text'], '自定义 system');
      expect(_isClaudeCodeRequest(captured), isTrue);
    });

    test('客户端原本有 anthropic-beta 时合并，不丢掉原有的值', () async {
      final captured = await _sendTo(
        AipConfig.apiBase,
        extraHeaders: {
          'anthropic-beta':
              'interleaved-thinking-2025-05-14, prompt-caching-scope-2026-01-05',
        },
      );
      final tokens = _betaTokens(captured.headers);
      expect(tokens, [
        'claude-code-20250219',
        'interleaved-thinking-2025-05-14',
        'prompt-caching-scope-2026-01-05',
      ]);
      expect(_isClaudeCodeRequest(captured), isTrue);
    });

    test('客户端原本的 anthropic-beta 已有 claude-code-20250219 时不重复', () async {
      final captured = await _sendTo(
        AipConfig.apiBase,
        extraHeaders: {
          'anthropic-beta':
              'claude-code-20250219,interleaved-thinking-2025-05-14',
        },
      );
      expect(_betaTokens(captured.headers), [
        'claude-code-20250219',
        'interleaved-thinking-2025-05-14',
      ]);
    });

    test('请求体里已有合规的 metadata.user_id 时保留，其他字段不丢', () async {
      final valid =
          '{"device_id":"abc123","account_uuid":"acc-1","session_id":"11111111-1111-4111-8111-111111111111"}';
      final captured = await _sendTo(
        AipConfig.apiBase,
        extraBody: {
          'metadata': {'user_id': valid, 'trace': 'keep'},
        },
      );
      final metadata = captured.body['metadata'] as Map;
      expect(metadata['user_id'], valid);
      expect(metadata['trace'], 'keep');
      expect(_isClaudeCodeRequest(captured), isTrue);
    });

    test('请求体里原有的 metadata.user_id 不合规时换成新的', () async {
      final captured = await _sendTo(
        AipConfig.apiBase,
        extraBody: {
          'metadata': {'user_id': 'not-a-user-id', 'trace': 'keep'},
        },
      );
      final metadata = captured.body['metadata'] as Map;
      expect(metadata['trace'], 'keep');
      expect(_parseMetadataUserId(metadata['user_id'] as String), isNotNull);
      expect(metadata['user_id'], isNot('not-a-user-id'));
      expect(_isClaudeCodeRequest(captured), isTrue);
    });
  });

  group('开关关掉', () {
    test('发往网关的请求不带任何 Claude Code 特征，其他头照旧', () async {
      await AipClaudeIdentity.instance.setEnabled(false);
      final captured = await _sendTo(
        AipConfig.apiBase,
        messages: [
          {'role': 'system', 'content': '你是一个有帮助的助手。'},
          {'role': 'user', 'content': '你好'},
        ],
      );
      final headers = captured.headers;
      expect(headers.containsKey('user-agent'), isFalse);
      expect(headers.containsKey('x-app'), isFalse);
      expect(headers.containsKey('anthropic-beta'), isFalse);
      expect(headers['anthropic-version'], '2023-06-01');
      expect(headers['x-api-key'], 'sk-test-key');
      // 请求体保持原样：system 还是字符串、没有 metadata
      expect(captured.body['system'], '你是一个有帮助的助手。');
      expect(captured.body.containsKey('metadata'), isFalse);
      expect(_isClaudeCodeRequest(captured), isFalse);
    });

    test('流式请求也不带', () async {
      await AipClaudeIdentity.instance.setEnabled(false);
      final captured = await _sendTo(AipConfig.apiBase, stream: true);
      expect(captured.headers.containsKey('user-agent'), isFalse);
      expect(captured.headers.containsKey('x-app'), isFalse);
      expect(captured.headers.containsKey('anthropic-beta'), isFalse);
      expect(captured.body.containsKey('system'), isFalse);
      expect(captured.body.containsKey('metadata'), isFalse);
      expect(_isClaudeCodeRequest(captured), isFalse);
    });

    test('别的服务商照旧不受影响', () async {
      await AipClaudeIdentity.instance.setEnabled(false);
      final captured = await _sendTo('https://api.anthropic.com/v1');
      expect(captured.headers.containsKey('user-agent'), isFalse);
      expect(captured.headers.containsKey('x-app'), isFalse);
      expect(captured.headers.containsKey('anthropic-beta'), isFalse);
      expect(captured.headers['x-api-key'], 'sk-test-key');
      expect(captured.body.containsKey('metadata'), isFalse);
    });
  });

  group('别的服务商（非网关主机）', () {
    test('开关开着也不带任何 Claude Code 特征', () async {
      final captured = await _sendTo(
        'https://api.anthropic.com/v1',
        messages: [
          {'role': 'system', 'content': '你是一个有帮助的助手。'},
          {'role': 'user', 'content': '你好'},
        ],
      );
      expect(captured.headers.containsKey('user-agent'), isFalse);
      expect(captured.headers.containsKey('x-app'), isFalse);
      expect(captured.headers.containsKey('anthropic-beta'), isFalse);
      expect(captured.headers['x-api-key'], 'sk-test-key');
      expect(captured.body['system'], '你是一个有帮助的助手。');
      expect(captured.body.containsKey('metadata'), isFalse);
      expect(_isClaudeCodeRequest(captured), isFalse);
    });
  });

  group('session_id 按聊天会话生成（0.2.8）', () {
    test('同一对话内续写：session_id、device_id 不变；不同对话 session_id 不同、device_id 相同', () async {
      final first = await _sendTo(AipConfig.apiBase, conversationId: 'conv-1');
      final second = await _sendTo(
        AipConfig.apiBase,
        conversationId: 'conv-1',
        messages: [
          {'role': 'user', 'content': '你好'},
          {'role': 'assistant', 'content': '你好！'},
          {'role': 'user', 'content': '再说一句'},
        ],
      );
      final other = await _sendTo(AipConfig.apiBase, conversationId: 'conv-2');
      final a = _ids(first);
      final b = _ids(second);
      final c = _ids(other);
      expect(b['session_id'], a['session_id']);
      expect(b['device_id'], a['device_id']);
      expect(c['session_id'], isNot(a['session_id']));
      expect(c['device_id'], a['device_id']);
      expect(_isClaudeCodeRequest(first), isTrue);
      expect(_isClaudeCodeRequest(second), isTrue);
      expect(_isClaudeCodeRequest(other), isTrue);
    });

    test('拿不到会话 id 时按进程一个：多次请求不变，且与会话 id 不同', () async {
      final a = _ids(await _sendTo(AipConfig.apiBase));
      final b = _ids(await _sendTo(AipConfig.apiBase));
      final withConv = _ids(
        await _sendTo(AipConfig.apiBase, conversationId: 'conv-1'),
      );
      expect(b['session_id'], a['session_id']);
      expect(withConv['session_id'], isNot(a['session_id']));
      expect(withConv['device_id'], a['device_id']);
    });

    test('App 重启后：同一对话重新生成 session_id，device_id 不变', () async {
      final before = _ids(
        await _sendTo(AipConfig.apiBase, conversationId: 'conv-1'),
      );
      // 模拟重启：内存状态清空，再读一遍本机设置
      AipClaudeIdentity.instance.debugReset();
      await AipClaudeIdentity.instance.load();
      final after = _ids(
        await _sendTo(AipConfig.apiBase, conversationId: 'conv-1'),
      );
      expect(after['session_id'], isNot(before['session_id']));
      expect(after['device_id'], before['device_id']);
    });

    test('session_id 不写进本机设置', () async {
      await _sendTo(AipConfig.apiBase, conversationId: 'conv-1');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('aip_claude_identity_session_id'), isNull);
      expect(prefs.getKeys(), isNot(contains('aip_claude_identity_session_id')));
    });
  });

  test('冷启动：还没手动 load 时，首个请求也会先读出保存的“关”（不按默认开处理）', () async {
    SharedPreferences.setMockInitialValues({'aip_claude_identity': false});
    AipClaudeIdentity.instance.debugReset();
    // 故意不调用 load()
    final captured = await _sendTo(AipConfig.apiBase);
    expect(captured.headers.containsKey('user-agent'), isFalse);
    expect(captured.headers.containsKey('x-app'), isFalse);
    expect(captured.body.containsKey('metadata'), isFalse);
    expect(_isClaudeCodeRequest(captured), isFalse);
  });

  test('改开关对之后的请求立即生效（不用重启）', () async {
    var captured = await _sendTo(AipConfig.apiBase);
    expect(_isClaudeCodeRequest(captured), isTrue);

    await AipClaudeIdentity.instance.setEnabled(false);
    captured = await _sendTo(AipConfig.apiBase);
    expect(_isClaudeCodeRequest(captured), isFalse);
    expect(captured.headers.containsKey('anthropic-beta'), isFalse);

    await AipClaudeIdentity.instance.setEnabled(true);
    captured = await _sendTo(AipConfig.apiBase);
    expect(_isClaudeCodeRequest(captured), isTrue);
    expect(_betaTokens(captured.headers), contains('claude-code-20250219'));
  });
}
