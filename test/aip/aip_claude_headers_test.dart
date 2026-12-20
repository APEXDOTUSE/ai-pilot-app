// 0.2.6：发往本平台网关（claude-gpt.cc）的 Claude 请求使用兼容的请求头（User-Agent / x-app），
// 避免部分分组的请求失败（手机上显示“模型那边暂时繁忙”）。别的服务商不带。
import 'dart:convert';

import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/providers/claude_official.dart';
import 'package:Kelivo/core/services/auth/claude_oauth_request.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

ProviderConfig _config(String baseUrl) => ProviderConfig(
  id: 'test',
  name: 'test',
  enabled: true,
  apiKey: 'sk-test-key',
  baseUrl: baseUrl,
  providerType: ProviderKind.claude,
);

/// 发一条不流式的请求，返回服务端收到的请求头。
Future<Map<String, String>> _headersSentTo(
  String baseUrl, {
  bool stream = false,
}) async {
  late Map<String, String> headers;
  final client = MockClient((request) async {
    headers = {
      for (final e in request.headers.entries) e.key.toLowerCase(): e.value,
    };
    final body = {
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
      jsonEncode(body),
      200,
      headers: {'content-type': 'application/json'},
    );
  });
  final streamChunks = sendClaudeStream(
    client,
    _config(baseUrl),
    'claude-opus-5-5',
    [
      {'role': 'user', 'content': '你好'},
    ],
    stream: stream,
  );
  await for (final StreamChunk _ in streamChunks) {}
  return headers;
}

void main() {
  test('发往本平台网关的 Claude 请求使用兼容的请求头', () async {
    final headers = await _headersSentTo(AipConfig.apiBase);
    expect(headers['user-agent'], 'claude-cli/$claudeCodeVersion (external, cli)');
    expect(headers['x-app'], 'cli');
    // 原来就有的头照旧
    expect(headers['x-api-key'], 'sk-test-key');
    expect(headers['anthropic-version'], '2023-06-01');
  });

  test('流式请求也带', () async {
    final headers = await _headersSentTo(AipConfig.apiBase, stream: true);
    expect(headers['user-agent'], 'claude-cli/$claudeCodeVersion (external, cli)');
    expect(headers['x-app'], 'cli');
  });

  test('别的服务商不带这套头', () async {
    final headers = await _headersSentTo('https://api.anthropic.com/v1');
    expect(headers.containsKey('user-agent'), isFalse);
    expect(headers.containsKey('x-app'), isFalse);
    expect(headers['x-api-key'], 'sk-test-key');
  });
}
