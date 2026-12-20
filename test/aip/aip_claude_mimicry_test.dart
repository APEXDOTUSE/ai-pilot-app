// 0.2.7：Claude Code 兼容格式的构造细节（lib/aip/aip_claude_mimicry.dart）。
// 指纹用例来自 sub2api 0.2.30 的 gateway_billing_block_test.go（Node.js 算出的固定输出）。
import 'dart:convert';

import 'package:Kelivo/aip/aip_claude_mimicry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('计费归因块指纹', () {
    const version = '2.1.283';
    const vectors = {
      '': '49b',
      'hi': '49b',
      'abcdefghijklmnopqrstuvwxyz': '2e9',
      '这是一个用于验证中文指纹计算的测试消息，请保持一致。': 'c7e',
      '你好世界呀': '4ed',
      'abcd中fg文ijklmnopqrst界': '183',
      '😀abcdefghijklmnopqrstuvwxyz': 'c16',
      'abcd😀fghijklmnopqrstuvwxyz': 'd96',
      'abc😀efghijklmnopqrstuvwxyz': 'd96',
      'abcd😀😀efghijklmnopqrstuvwxyz': '0e9',
      'abcd\u0000fg\u0000hijklmnopqrs\u0000': '03e',
    };
    vectors.forEach((text, expected) {
      test('“$text” → $expected', () {
        expect(aipBillingFingerprint(text, version), expected);
      });
    });

    test('归因块文本格式', () {
      expect(
        aipBillingAttributionText('abcdefghijklmnopqrstuvwxyz', version),
        'x-anthropic-billing-header: cc_version=2.1.283.2e9; cc_entrypoint=cli;',
      );
    });

    test('首条用户消息：字符串或 text 块都能取到，跳过 assistant', () {
      expect(
        aipFirstUserText([
          {'role': 'assistant', 'content': '忽略'},
          {'role': 'user', 'content': '你好世界'},
        ]),
        '你好世界',
      );
      expect(
        aipFirstUserText([
          {
            'role': 'user',
            'content': [
              {'type': 'image', 'source': {}},
              {'type': 'text', 'text': '第一段'},
            ],
          },
        ]),
        '第一段',
      );
      expect(aipFirstUserText('not a list'), '');
    });
  });

  group('anthropic-beta 合并', () {
    test('原本没有：只放 claude-code-20250219', () {
      expect(aipMergedBetaHeader(null), 'claude-code-20250219');
      expect(aipMergedBetaHeader(''), 'claude-code-20250219');
    });

    test('原本有别的值：保留并补上 claude-code-20250219', () {
      expect(
        aipMergedBetaHeader('interleaved-thinking-2025-05-14, foo'),
        'claude-code-20250219,interleaved-thinking-2025-05-14,foo',
      );
    });

    test('原本已有 claude-code-20250219：不重复', () {
      expect(
        aipMergedBetaHeader('claude-code-20250219, interleaved-thinking-2025-05-14'),
        'claude-code-20250219,interleaved-thinking-2025-05-14',
      );
      expect(
        aipMergedBetaHeader('foo, claude-code-20250219'),
        'foo,claude-code-20250219',
      );
    });

    test('请求头里大小写不同的同名键合并成一个', () {
      final headers = <String, String>{
        'Anthropic-Beta': 'foo',
        'anthropic-beta': 'bar',
        'x-api-key': 'sk-test-key',
      };
      applyAipClaudeCodeBeta(headers);
      expect(headers.keys.where((k) => k.toLowerCase() == 'anthropic-beta'), [
        'anthropic-beta',
      ]);
      expect(headers['anthropic-beta'], 'claude-code-20250219,foo,bar');
      expect(headers['x-api-key'], 'sk-test-key');
    });
  });

  group('metadata.user_id', () {
    test('生成的新 JSON 格式能被解析', () {
      final raw = aipMetadataUserId(
        deviceId: 'a' * 64,
        sessionId: '11111111-1111-4111-8111-111111111111',
      );
      final decoded = jsonDecode(raw) as Map;
      expect(decoded, {
        'device_id': 'a' * 64,
        'account_uuid': '',
        'session_id': '11111111-1111-4111-8111-111111111111',
      });
      expect(aipIsValidMetadataUserId(raw), isTrue);
    });

    test('对照 ParseMetadataUserID：JSON 新旧格式、旧拼接格式、无效值', () {
      expect(
        aipIsValidMetadataUserId(
          '{"device_id":"abc","session_id":"s"}',
        ),
        isTrue,
      );
      expect(
        aipIsValidMetadataUserId(
          '{"device_id":"","session_id":"s"}',
        ),
        isFalse,
      );
      expect(
        aipIsValidMetadataUserId(
          '{"device_id":"abc","session_id":""}',
        ),
        isFalse,
      );
      expect(aipIsValidMetadataUserId('{not json'), isFalse);
      expect(aipIsValidMetadataUserId('{"device_id":123,"session_id":"s"}'), isFalse);
      expect(
        aipIsValidMetadataUserId(
          'user_${'a' * 64}_account__session_11111111-1111-4111-8111-111111111111',
        ),
        isTrue,
      );
      expect(
        aipIsValidMetadataUserId(
          'user_${'a' * 64}_account_11111111-1111-4111-8111-111111111111_session_11111111-1111-4111-8111-111111111111',
        ),
        isTrue,
      );
      expect(aipIsValidMetadataUserId(''), isFalse);
      expect(aipIsValidMetadataUserId('user_abc_account__session_x'), isFalse);
      expect(aipIsValidMetadataUserId('random'), isFalse);
    });
  });

  group('system 数组', () {
    const billing =
        'x-anthropic-billing-header: cc_version=2.1.326.abc; cc_entrypoint=cli;';

    test('没有 system：只有计费块', () {
      final blocks = aipSystemWithBilling(null, billing);
      expect(blocks, [
        {'type': 'text', 'text': billing},
      ]);
    });

    test('字符串 system：计费块在前，原文完整在后', () {
      final blocks = aipSystemWithBilling('你是助手', billing);
      expect(blocks, [
        {'type': 'text', 'text': billing},
        {'type': 'text', 'text': '你是助手'},
      ]);
    });

    test('数组 system：原有块原样保留（含 cache_control）', () {
      final blocks = aipSystemWithBilling([
        {
          'type': 'text',
          'text': '块一',
          'cache_control': {'type': 'ephemeral'},
        },
        {'type': 'text', 'text': '块二'},
      ], billing);
      expect(blocks, hasLength(3));
      expect(blocks[0], {'type': 'text', 'text': billing});
      expect(blocks[1]['text'], '块一');
      expect(blocks[1]['cache_control'], {'type': 'ephemeral'});
      expect(blocks[2]['text'], '块二');
    });

    test('识别是否已有计费块', () {
      expect(aipHasBillingBlock(billing), isTrue);
      expect(aipHasBillingBlock([{'type': 'text', 'text': billing}]), isTrue);
      expect(
        aipHasBillingBlock([
          {'type': 'text', 'text': '普通 system'},
        ]),
        isFalse,
      );
      expect(aipHasBillingBlock('普通 system'), isFalse);
      expect(aipHasBillingBlock(null), isFalse);
      // 只带前缀、没有 cc_entrypoint= 不算
      expect(
        aipHasBillingBlock([
          {'type': 'text', 'text': 'x-anthropic-billing-header: 别的'},
        ]),
        isFalse,
      );
    });

    test('applyAipClaudeCodeBody：没有 system 时补数组；字符串本身是计费块时不再加一块', () {
      final body1 = <String, dynamic>{
        'messages': [
          {'role': 'user', 'content': '你好'},
        ],
      };
      applyAipClaudeCodeBody(
        body1,
        version: '2.1.326',
        deviceId: 'd' * 64,
        sessionId: 's',
      );
      final system1 = body1['system'] as List;
      expect(system1, hasLength(1));
      expect(
        (system1.first as Map)['text'],
        startsWith('x-anthropic-billing-header: cc_version=2.1.326.'),
      );
      expect((body1['metadata'] as Map)['user_id'], isA<String>());

      final body2 = <String, dynamic>{
        'system': billing,
        'messages': const [],
      };
      applyAipClaudeCodeBody(
        body2,
        version: '2.1.326',
        deviceId: 'd' * 64,
        sessionId: 's',
      );
      expect(body2['system'], [
        {'type': 'text', 'text': billing},
      ]);
    });
  });
}
