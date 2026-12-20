// 0.2.8 回归：自动压缩 / overflow 重试时，RequestHistoryContext.projectCandidate 重拼
// system 必须保留 buildBody 塞进去的计费归因块（x-anthropic-billing-header…cc_entrypoint=），
// 否则该会话之后的请求会缺少计费归因块。
// 这里走真实路径：sendClaudeStream（含 aip_claude_mimicry）+ RequestHistoryContext.prepare/
// recoverOverflow，用 MockClient 抓请求，不访问网络。
import 'dart:convert';

import 'package:Kelivo/aip/aip_claude_identity.dart';
import 'package:Kelivo/aip/aip_claude_mimicry.dart';
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/core/models/carried_original.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/providers/claude_official.dart';
import 'package:Kelivo/core/services/api/request_history_context.dart';
import 'package:Kelivo/core/services/api/request_image_context.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

ProviderConfig _config() => ProviderConfig(
  id: 'aip',
  name: 'aip',
  enabled: true,
  apiKey: 'sk-test-key',
  baseUrl: AipConfig.apiBase,
  providerType: ProviderKind.claude,
);

Map<String, dynamic> _okReply() => {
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

List<Map<String, dynamic>> _messages() => RequestHistoryContext.identify([
  {'role': 'system', 'content': 'OLD_RULES'},
  {
    'role': 'user',
    'content': 'OLD_FACTS',
    imageContextOwnerKey: 'old-user',
  },
  {
    'role': 'assistant',
    'content': 'OLD_ANSWER',
    imageContextOwnerKey: 'old-assistant',
  },
  {
    'role': 'user',
    'content': 'CURRENT_QUESTION',
    imageContextOwnerKey: 'current',
  },
]);

List<Map<String, dynamic>> _replacement() => [
  {'role': 'system', 'content': 'CURRENT_RULES'},
  {
    'role': 'user',
    'content': 'EDITED_COPY',
    imageContextOwnerKey: '${carriedPrefix}op:old-user',
  },
  {
    'role': 'assistant',
    'content': 'FROZEN_REPLY',
    imageContextOwnerKey: '${carriedReplyPrefix}op:old-user',
  },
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

bool _hasBillingBlock(Map<String, dynamic> body) {
  final system = body['system'];
  if (system is! List || system.isEmpty) return false;
  final first = system.first;
  return first is Map &&
      first['text'] is String &&
      (first['text'] as String).startsWith('x-anthropic-billing-header') &&
      (first['text'] as String).contains('cc_entrypoint=');
}

String? _billingText(Map<String, dynamic> body) {
  final system = body['system'];
  if (system is! List) return null;
  for (final entry in system) {
    if (entry is Map &&
        entry['text'] is String &&
        (entry['text'] as String).startsWith('x-anthropic-billing-header')) {
      return entry['text'] as String;
    }
  }
  return null;
}

String? _systemTextAt(Map<String, dynamic> body, int index) {
  final system = body['system'];
  if (system is! List || system.length <= index) return null;
  final entry = system[index];
  return entry is Map ? entry['text'] as String? : null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AipClaudeIdentity.instance.debugReset();
    await AipClaudeIdentity.instance.load();
  });

  tearDown(() => AipClaudeIdentity.instance.debugReset());

  test('自动压缩（beforeRequest 换掉历史）：压缩后的请求仍带计费块，原 system 文本被换掉，格式齐全', () async {
    final requests = <Map<String, dynamic>>[];
    final client = MockClient((request) async {
      requests.add(
        (jsonDecode(request.body) as Map).cast<String, dynamic>(),
      );
      return http.Response(
        jsonEncode(_okReply()),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    addTearDown(client.close);

    final history = RequestHistoryContext(
      currentUserId: 'current',
      targetMessageId: 'answer',
      isCancelled: () => false,
      beforeRequest: (body, project, overflow) async {
        expect(overflow, isFalse);
        final candidate = project(_replacement());
        expect(jsonEncode(candidate), isNot(contains('OLD_FACTS')));
        return _replacement();
      },
    );
    await history
        .run(
          () => sendClaudeStream(
            client,
            _config(),
            'claude-opus-5-5',
            _messages(),
            stream: false,
            conversationId: 'conv-compress',
          ),
        )
        .drain<void>();

    expect(requests, hasLength(1));
    final body = requests.single;
    // 计费块还在，且在首块
    expect(_hasBillingBlock(body), isTrue);
    expect(
      _billingText(body),
      matches(
        RegExp(
          r'^x-anthropic-billing-header: cc_version=.+\.[0-9a-f]{3}; cc_entrypoint=cli;$',
        ),
      ),
    );
    // 压缩后的 system 文本放在计费块后面
    expect(body['system'], hasLength(2));
    expect(_systemTextAt(body, 1), 'CURRENT_RULES');
    // 聊天消息确实是压缩后的
    final encoded = jsonEncode(body);
    expect(encoded, contains('EDITED_COPY'));
    expect(encoded, contains('FROZEN_REPLY'));
    expect(encoded, contains('HISTORY_SUMMARY'));
    expect(encoded, isNot(contains('OLD_FACTS')));
    expect(encoded, isNot(contains('OLD_RULES')));
    // metadata.user_id 仍是合规的新格式
    final metadata = body['metadata'] as Map;
    expect(aipIsValidMetadataUserId(metadata['user_id'] as String), isTrue);
  });

  test('overflow 重试：第一次被拒后重发压缩版，计费块原样保留且不重复', () async {
    final requests = <Map<String, dynamic>>[];
    final client = MockClient((request) async {
      final body = (jsonDecode(request.body) as Map).cast<String, dynamic>();
      requests.add(body);
      if (requests.length == 1) {
        return http.Response(
          jsonEncode({
            'type': 'error',
            'error': {
              'type': 'invalid_request_error',
              'message':
                  'prompt is too long: 210000 tokens > 200000 maximum',
            },
          }),
          400,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        jsonEncode(_okReply()),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    addTearDown(client.close);

    var overflowCalls = 0;
    final history = RequestHistoryContext(
      currentUserId: 'current',
      targetMessageId: 'answer',
      isCancelled: () => false,
      beforeRequest: (body, project, overflow) async {
        if (!overflow) return null;
        overflowCalls++;
        final candidate = project(_replacement());
        expect(jsonEncode(candidate), isNot(contains('OLD_FACTS')));
        return _replacement();
      },
    );
    await history
        .run(
          () => history.recoverOverflow(
            () => sendClaudeStream(
              client,
              _config(),
              'claude-opus-5-5',
              _messages(),
              stream: false,
              conversationId: 'conv-overflow',
            ),
          ),
        )
        .drain<void>();

    expect(overflowCalls, 1);
    expect(requests, hasLength(2));
    final first = requests[0];
    final retry = requests[1];

    // 第一次：原始历史 + 计费块 + OLD_RULES
    expect(_hasBillingBlock(first), isTrue);
    expect(jsonEncode(first), contains('OLD_FACTS'));
    expect(_systemTextAt(first, 1), 'OLD_RULES');

    // 重试：压缩后的历史，system 里计费块还在（首块），文本换成 CURRENT_RULES，不重复
    expect(_hasBillingBlock(retry), isTrue);
    final system = retry['system'] as List;
    final billingCount = system
        .whereType<Map>()
        .where(
          (e) =>
              e['text'] is String &&
              (e['text'] as String).startsWith('x-anthropic-billing-header'),
        )
        .length;
    expect(billingCount, 1);
    expect(system, hasLength(2));
    expect(_systemTextAt(retry, 1), 'CURRENT_RULES');
    // 计费块文本和第一次完全一致（同一对话、同一首条用户消息算出的指纹）
    expect(_billingText(retry), _billingText(first));
    final encoded = jsonEncode(retry);
    expect(encoded, contains('HISTORY_SUMMARY'));
    expect(encoded, isNot(contains('OLD_FACTS')));
    expect(encoded, isNot(contains('OLD_RULES')));
    expect(aipIsValidMetadataUserId((retry['metadata'] as Map)['user_id'] as String), isTrue);
    // 同一对话内 session_id 不变
    expect(
      jsonDecode((retry['metadata'] as Map)['user_id'] as String)['session_id'],
      jsonDecode((first['metadata'] as Map)['user_id'] as String)['session_id'],
    );
  });

  test('已有计费块（用户自定义 system 数组）经过压缩后仍保留原块，不重复、顺序不乱', () async {
    const customBilling =
        'x-anthropic-billing-header: cc_version=2.1.326.abc; cc_entrypoint=cli;';
    final requests = <Map<String, dynamic>>[];
    final client = MockClient((request) async {
      requests.add(
        (jsonDecode(request.body) as Map).cast<String, dynamic>(),
      );
      return http.Response(
        jsonEncode(_okReply()),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    addTearDown(client.close);

    final history = RequestHistoryContext(
      currentUserId: 'current',
      targetMessageId: 'answer',
      isCancelled: () => false,
      beforeRequest: (body, project, overflow) async => _replacement(),
    );
    await history
        .run(
          () => sendClaudeStream(
            client,
            _config(),
            'claude-opus-5-5',
            _messages(),
            stream: false,
            conversationId: 'conv-existing',
            extraBody: {
              'system': [
                {'type': 'text', 'text': customBilling},
                {'type': 'text', 'text': '自定义 system'},
              ],
            },
          ),
        )
        .drain<void>();

    expect(requests, hasLength(1));
    final body = requests.single;
    final system = (body['system'] as List).cast<Map>();
    expect(system, hasLength(2));
    expect(system[0]['text'], customBilling);
    expect(system[1]['text'], 'CURRENT_RULES');
    expect(jsonEncode(body), isNot(contains('自定义 system')));
  });
}
