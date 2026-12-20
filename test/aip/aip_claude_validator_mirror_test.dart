// 自查（0.2.8）：对照 sub2api 0.2.30 的 claude_code_validator_test.go 用例，
// 核对 test/aip/support/s2a_claude_code_validator.dart 这份 Dart 版与 Go 版判定一致。
import 'package:flutter_test/flutter_test.dart';

import 'support/s2a_claude_code_validator.dart';

const _jsonUserId =
    '{"device_id":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","account_uuid":"","session_id":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}';
const _legacyUserId =
    'user_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_account__session_aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

Map<String, String> _headers({
  String ua = 'claude-cli/2.1.220 (external, cli)',
  String? xApp = 'cli',
  String? beta = 'claude-code-20250219',
  String? version = '2023-06-01',
}) => {
  'user-agent': ua,
  if (xApp != null) 'x-app': xApp,
  if (beta != null) 'anthropic-beta': beta,
  if (version != null) 'anthropic-version': version,
};

String _monitorPrompt() {
  final filler = 'You review tool calls for an autonomous coding agent.\n' * 250;
  return '$s2aSecurityMonitorPrefix\n\n$filler\n'
      '## Threat Model\n- `<transcript>`:\n## HARD BLOCK\n## SOFT BLOCK\n'
      '## Classification Process\n## Output Format\n<block>yes</block>\n'
      '<block>no</block>\n';
}

void main() {
  group('请求格式检查规则 Dart 版对照 Go 用例', () {
    test('max_tokens=1 探测请求绕过（UA 已验证）；非 claude-cli UA 不通过', () {
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/messages',
          headers: {'user-agent': 'claude-cli/1.2.3 (darwin; arm64)'},
          body: {'model': 'claude-haiku-4-5', 'max_tokens': 1},
        ),
        isTrue,
      );
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/messages',
          headers: {'user-agent': 'curl/8.0.0'},
          body: {'model': 'claude-haiku-4-5', 'max_tokens': 1},
          maxTokensOneHaikuProbeContext: true,
        ),
        isFalse,
      );
      // max_tokens=2 不是探测请求：没有 system prompt 仍按严格规则检查并被拒
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/messages',
          headers: {'user-agent': 'claude-cli/1.2.3 (darwin; arm64)'},
          body: {'model': 'claude-haiku-4-5', 'max_tokens': 2},
        ),
        isFalse,
      );
    });

    test('count_tokens 路径只看 UA', () {
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/messages/count_tokens',
          headers: {'user-agent': 'claude-cli/2.1.156 (Claude Code)'},
          body: {'model': 'claude-opus-4-8'},
        ),
        isTrue,
      );
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/messages/count_tokens',
          headers: {'user-agent': 'curl/8.0.0'},
          body: {'model': 'claude-opus-4-8'},
        ),
        isFalse,
      );
    });

    test('非 messages 路径只看 UA', () {
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/models',
          headers: {'user-agent': 'claude-cli/2.1.156 (Claude Code)'},
        ),
        isTrue,
      );
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/models',
          headers: {'user-agent': 'Dart/3.9 (dart:io)'},
        ),
        isFalse,
      );
    });

    test('完整请求：旧格式 user_id + 系统提示词', () {
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/messages',
          headers: _headers(
            ua: 'claude-cli/2.1.156 (Claude Code)',
            xApp: 'claude-code',
          ),
          body: {
            'model': 'claude-opus-4-8',
            'stream': true,
            'system': [
              {
                'type': 'text',
                'text':
                    "You are Claude Code, Anthropic's official CLI for Claude.",
              },
            ],
            'metadata': {'user_id': _legacyUserId},
          },
        ),
        isTrue,
      );
      expect(s2aParseMetadataUserId(_legacyUserId)!.sessionId,
          'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
      expect(s2aParseMetadataUserId(_jsonUserId)!.isNew, isTrue);
      expect(s2aParseMetadataUserId('invalid'), isNull);
    });

    test('计费归因块可单独通过（无系统提示词、有/无 cch、vscode 入口都认）', () {
      const unrelated = 'Some unrelated system prompt that does not resemble Claude Code.';
      expect(s2aBestSimilarityScore(unrelated), lessThan(0.5));
      for (final billing in [
        'x-anthropic-billing-header: cc_version=2.1.162.884; cc_entrypoint=cli; cch=d8726;',
        'x-anthropic-billing-header: cc_version=2.1.162.884; cc_entrypoint=cli;',
        'x-anthropic-billing-header: cc_version=2.1.181.f17; cc_entrypoint=claude-vscode;',
      ]) {
        expect(
          s2aClaudeCodeValidate(
            path: '/v1/messages',
            headers: _headers(),
            body: {
              'model': 'claude-3-5-haiku-20241022',
              'system': [
                {'type': 'text', 'text': billing},
                {'type': 'text', 'text': unrelated},
              ],
              'metadata': {'user_id': _jsonUserId},
            },
          ),
          isTrue,
          reason: billing,
        );
      }
      // 没有 cc_entrypoint= 不算
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/messages',
          headers: _headers(),
          body: {
            'model': 'claude-3-5-haiku-20241022',
            'system': [
              {
                'type': 'text',
                'text':
                    'x-anthropic-billing-header: cc_version=2.1.162.884; cch=d8726;',
              },
              {'type': 'text', 'text': unrelated},
            ],
            'metadata': {'user_id': _jsonUserId},
          },
        ),
        isFalse,
      );
      // 计费块不能绕过 UA 检查
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/messages',
          headers: _headers(ua: 'curl/8.0.0'),
          body: {
            'model': 'claude-3-5-haiku-20241022',
            'system': [
              {
                'type': 'text',
                'text':
                    'x-anthropic-billing-header: cc_version=2.1.162.884; cc_entrypoint=cli;',
              },
            ],
          },
        ),
        isFalse,
      );
    });

    test('缺头 / 缺 metadata / user_id 不合规 / 无关提示词都不通过', () {
      final validBody = {
        'model': 'claude-haiku-4-5-20251001',
        'system': [
          {
            'type': 'text',
            'text': "You are Claude Code, Anthropic's official CLI for Claude.",
          },
        ],
        'metadata': {'user_id': _jsonUserId},
      };
      bool run(Map<String, String> h, Map<String, dynamic> b) =>
          s2aClaudeCodeValidate(path: '/v1/messages', headers: h, body: b);
      expect(run(_headers(), validBody), isTrue);
      expect(run(_headers(xApp: null), validBody), isFalse);
      expect(run(_headers(beta: null), validBody), isFalse);
      expect(run(_headers(version: null), validBody), isFalse);
      expect(
        run(_headers(), {
          'model': 'claude-haiku-4-5-20251001',
          'system': validBody['system'],
        }),
        isFalse,
      );
      expect(
        run(_headers(), {
          'model': 'claude-haiku-4-5-20251001',
          'system': validBody['system'],
          'metadata': {'user_id': 'invalid'},
        }),
        isFalse,
      );
      expect(
        run(_headers(), {
          'model': 'claude-haiku-4-5-20251001',
          'system': [
            {'type': 'text', 'text': 'You are a different coding assistant.'},
          ],
          'metadata': {'user_id': _jsonUserId},
        }),
        isFalse,
      );
    });

    test('安全监视器分类器提示词规则（前缀 + 长度 + 全部标记）', () {
      final monitor = _monitorPrompt();
      expect(s2aBestSimilarityScore(monitor), lessThan(0.5));
      bool run(Object systemText) => s2aClaudeCodeValidate(
        path: '/v1/messages',
        headers: _headers(),
        body: {
          'model': 'claude-haiku-4-5-20251001',
          'system': [
            {'type': 'text', 'text': systemText},
          ],
          'metadata': {'user_id': _jsonUserId},
        },
      );
      expect(run(monitor), isTrue);
      // 后面追加会话上下文块（2 个 entry）照样认
      expect(
        s2aClaudeCodeValidate(
          path: '/v1/messages',
          headers: _headers(),
          body: {
            'model': 'claude-haiku-4-5-20251001',
            'system': [
              {'type': 'text', 'text': monitor},
              {'type': 'text', 'text': '\n\n## Session Context\n\n- testuser'},
            ],
            'metadata': {'user_id': _jsonUserId},
          },
        ),
        isTrue,
      );
      // 只有开头一句、任意改写的后缀、篡改（少一个标记）都不认
      expect(
        run('You are a security monitor for autonomous AI coding agents.'),
        isFalse,
      );
      expect(
        run(
          'You are a security monitor for autonomous AI coding agents.\n\n'
          '${'This is arbitrary altered classifier content. ' * 300}',
        ),
        isFalse,
      );
      expect(run(monitor.replaceAll('## HARD BLOCK', '## ALTERED BLOCK')), isFalse);
    });
  });
}
