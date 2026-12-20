// 模型那边（上游）的报错换成人话 + “繁忙”时自动重试（0.2.0）：lib/aip/aip_upstream_error.dart。
//   - 认得出：过载 / 繁忙、限流、出错；Claude 与 GPT 两种格式；HTTP 状态码不是 200 的，
//     和 HTTP 200 之后在流里出现的一行错误；
//   - 给用户看一句人话，服务端的原文收进可以展开的“详情”，不出现 App 自己拼的前缀；
//   - 繁忙这一类在还没显示任何回复内容时自动重试 2 次（先等 3 秒，再等 10 秒），
//     已经显示了内容的不重试。
// 下半部分用正式地址跑真的请求（连接被改接到本机的假网关），看实际发了几次请求。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/aip_upstream_error.dart';
import 'package:Kelivo/core/models/auto_retry_options.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_helpers.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/retry_policy.dart';
import 'package:Kelivo/core/services/api/stream/retrying_stream.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/core/services/network/provider_http_exception.dart';
import 'package:Kelivo/features/home/controllers/streaming_content_notifier.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:markstream/markstream_core.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

/// 负责人手机上那一条的原样：HTTP 200 之后流里的一行。
const _gptOverloadedLine =
    '{"error":{"type":"upstream_error","message":"Our servers are currently overloaded. Please try again later."}}';
const _claudeOverloadedLine =
    '{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}';

ProviderHttpException _http(int status, String body) => ProviderHttpException(
  http.Response.bytes(
    utf8.encode(body),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  ),
  body,
);

/// 流里的一行错误，经上游的解码函数变成它抛出来的那个异常。
Object _inStream(String line) {
  try {
    throwIfInBandStreamError(line);
  } catch (e) {
    return e;
  }
  fail('这一行没有被认成错误：$line');
}

String _text(MarkdownNode node) =>
    node is TextNode ? node.text : node.children.map(_text).join();

AutoRetryOptions _fast() => AutoRetryOptions(
  enabled: true,
  maxRetries: 2,
  initialDelayMs: 30,
  multiplier: 2,
  maxDelayMs: 60,
  jitter: false,
  retryOnNetworkError: false,
  retryStatusCodes: const <int>{},
  retryKeywords: const <String>[],
  stopKeywords: const <String>[],
);

String _sse(List<(String?, Map<String, dynamic>)> events, {bool done = false}) {
  final out = StringBuffer();
  for (final (name, data) in events) {
    if (name != null) out.write('event: $name\n');
    out.write('data: ${jsonEncode(data)}\n\n');
  }
  if (done) out.write('data: [DONE]\n\n');
  return out.toString();
}

const _claudeStart = (
  'message_start',
  {
    'type': 'message_start',
    'message': {
      'id': 'msg_1',
      'type': 'message',
      'role': 'assistant',
      'model': 'claude-opus-5-5',
      'content': <dynamic>[],
      'usage': {'input_tokens': 5, 'output_tokens': 1},
    },
  },
);

List<(String?, Map<String, dynamic>)> _claudeText(String text) => [
  (
    'content_block_start',
    {
      'type': 'content_block_start',
      'index': 0,
      'content_block': {'type': 'text', 'text': ''},
    },
  ),
  (
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': text},
    },
  ),
];

final _claudeOk = _sse([
  _claudeStart,
  ..._claudeText('你好！'),
  ('content_block_stop', {'type': 'content_block_stop', 'index': 0}),
  (
    'message_delta',
    {
      'type': 'message_delta',
      'delta': {'stop_reason': 'end_turn', 'stop_sequence': null},
      'usage': {'output_tokens': 3},
    },
  ),
  ('message_stop', {'type': 'message_stop'}),
]);

/// 开头先来一条 message_start（带用量），紧接着就是过载——这时还没有任何回复内容。
final _claudeBusyAfterStart =
    '${_sse([_claudeStart])}event: error\ndata: $_claudeOverloadedLine\n\n';

/// 已经出了半句话之后才过载。
final _claudeBusyAfterText =
    '${_sse([_claudeStart, ..._claudeText('只有半句，')])}'
    'event: error\ndata: $_claudeOverloadedLine\n\n';

Map<String, dynamic> _gptChunk(Map<String, dynamic> delta, {String? finish}) =>
    {
      'id': 'chatcmpl-1',
      'object': 'chat.completion.chunk',
      'model': 'gpt-6.1-sol',
      'choices': [
        {'index': 0, 'delta': delta, 'finish_reason': finish},
      ],
    };

final _gptOk = _sse([
  (null, _gptChunk({'role': 'assistant', 'content': ''})),
  (null, _gptChunk({'content': '你好，我是 GPT。'})),
  (null, _gptChunk(<String, dynamic>{}, finish: 'stop')),
], done: true);

const _gptBusy = 'data: $_gptOverloadedLine\n\n';

/// 假网关对一次对话请求的回答：状态码 + 正文（200 时正文是事件流）。
typedef _Reply = ({int status, String body});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('认得出哪一类', () {
    test('负责人手机上那一条：HTTP 200 之后流里的一行 upstream_error / overloaded → 繁忙', () {
      final error = _inStream(_gptOverloadedLine);
      expect(
        error.toString(),
        'HttpException: Provider error (upstream_error): '
        'Our servers are currently overloaded. Please try again later.',
        reason: '改之前界面上显示的就是这一串',
      );
      final found = AipUpstreamErrors.classify(error)!;
      expect(found.kind, AipUpstreamKind.busy);
      expect(AipUpstreamErrors.isBusy(error), isTrue);
      // 人话里没有 App 自己拼的前缀，也没有英文原文
      final summary = found.summary();
      expect(summary, startsWith('模型那边暂时繁忙（503 / 过载）。'));
      expect(summary, contains('“Claude Code 模拟”'));
      for (final banned in [
        'Provider error',
        'HttpException',
        'upstream_error',
      ]) {
        expect(summary.contains(banned), isFalse, reason: banned);
      }
      // 原文在详情里，去掉了前缀
      expect(
        found.raw,
        'upstream_error: Our servers are currently overloaded. Please try again later.',
      );
    });

    test('繁忙：Claude 与 GPT、流里的和带状态码的都认', () {
      final cases = <Object>[
        // Claude：流里的 event: error
        _inStream(_claudeOverloadedLine),
        // Claude：HTTP 529
        _http(529, _claudeOverloadedLine),
        // GPT：HTTP 503
        _http(
          503,
          '{"error":{"message":"The server is currently overloaded with other requests. '
          'Sorry about that!","type":"server_error","param":null,"code":null}}',
        ),
        // GPT Responses：流里的 error 事件
        _inStream(
          '{"type":"error","code":"server_is_overloaded","message":"Our servers are currently overloaded."}',
        ),
        // GPT Responses：response.failed
        _inStream(
          '{"type":"response.failed","response":{"status":"failed","error":'
          '{"code":"server_is_overloaded","message":"Our servers are currently overloaded."}}}',
        ),
        // 网关 / 反向代理：502、503（正文是网页或一句话）
        _http(502, '<html><head><title>502 Bad Gateway</title></head></html>'),
        _http(503, 'Service Unavailable'),
        _http(
          503,
          '{"error":{"type":"api_error","message":"No available accounts"}}',
        ),
        // 中文的说法
        _inStream(
          '{"error":{"type":"upstream_error","message":"当前模型负载过高，服务繁忙"}}',
        ),
      ];
      for (final error in cases) {
        expect(
          AipUpstreamErrors.classify(error)?.kind,
          AipUpstreamKind.busy,
          reason: '$error',
        );
      }
    });

    test('限流：429、rate_limit（两家的写法）、并发太多', () {
      final cases = <Object>[
        _http(
          429,
          '{"type":"error","error":{"type":"rate_limit_error","message":'
          '"This request would exceed the rate limit for your organization"}}',
        ),
        _http(
          429,
          '{"error":{"message":"Rate limit reached for requests","type":"requests",'
          '"code":"rate_limit_exceeded"}}',
        ),
        _inStream(
          '{"type":"error","error":{"type":"rate_limit_error","message":"Too many requests"}}',
        ),
        _inStream(
          '{"error":{"type":"upstream_error","message":"Too Many Requests"}}',
        ),
        _http(429, '{"error":{"message":"并发请求数已达上限"}}'),
      ];
      for (final error in cases) {
        final found = AipUpstreamErrors.classify(error);
        expect(found?.kind, AipUpstreamKind.rateLimited, reason: '$error');
        expect(found!.summary(), contains('限流'));
        expect(AipUpstreamErrors.isBusy(error), isFalse);
      }
    });

    test('上游出错：upstream_error（没说是过载）、api_error、500、504', () {
      final cases = <Object>[
        _inStream(
          '{"error":{"type":"upstream_error","message":"Upstream request failed"}}',
        ),
        _inStream(
          '{"type":"error","error":{"type":"api_error","message":"Internal server error"}}',
        ),
        _http(500, '{"error":{"message":"boom","type":"server_error"}}'),
        _http(504, 'Gateway Timeout'),
        _inStream('{"type":"response.failed","response":{"status":"failed"}}'),
      ];
      for (final error in cases) {
        final found = AipUpstreamErrors.classify(error);
        expect(found?.kind, AipUpstreamKind.failed, reason: '$error');
        expect(found!.summary(), contains('模型那边出了点问题'));
        expect(AipUpstreamErrors.isBusy(error), isFalse, reason: '不属于繁忙，不自动重试');
      }
    });

    test('不归这里管的照旧：余额不足、账号停用、密钥无效、请求太大、图片问题、普通的网络错误', () {
      final cases = <Object>[
        _http(
          429,
          '{"error":{"message":"You exceeded your current quota","code":"insufficient_quota"}}',
        ),
        _http(
          403,
          '{"code":403,"reason":"INSUFFICIENT_BALANCE","message":"余额不足"}',
        ),
        _http(403, '{"code":403,"reason":"USER_INACTIVE","message":"x"}'),
        _http(401, '{"error":{"message":"Invalid API key"}}'),
        _http(413, 'Request Entity Too Large'),
        _http(
          400,
          '{"error":{"type":"invalid_request_error","message":"image exceeds 5 MB"}}',
        ),
        _http(
          400,
          '{"error":{"message":"This model\'s maximum context length is 200000 tokens"}}',
        ),
        const SocketException('Connection refused'),
        TimeoutException('x'),
        Exception('servers overloaded'),
        StateError('rate limit'),
      ];
      for (final error in cases) {
        expect(AipUpstreamErrors.classify(error), isNull, reason: '$error');
        expect(AipUpstreamErrors.isBusy(error), isFalse);
      }
    });
  });

  group('给用户看的样子', () {
    test('气泡里：一句人话 + 可以展开的“详情”（原文），不直接堆 HttpException', () {
      final found = AipUpstreamErrors.classify(_inStream(_gptOverloadedLine))!;
      final message = found.message();
      expect(message, startsWith('模型那边暂时繁忙（503 / 过载）。'));
      expect(message.contains('HttpException'), isFalse);
      expect(message.contains('Provider error'), isFalse);

      // 交给界面用的那个 Markdown 解析器：一段话 + 一个折叠块（默认收起），原文在折叠块里的代码块中
      final doc = const BlockParser().parse(message);
      expect(doc.children.map((n) => n.type), ['paragraph', 'details']);
      expect(_text(doc.children.first), found.summary());
      final details = doc.children.last as DetailsNode;
      expect(details.open, isFalse, reason: '默认收起');
      expect(details.closed, isTrue);
      expect(details.children.map((n) => n.type), [
        'details_summary',
        'code_block',
      ]);
      expect(_text(details.children.first), '详情');
      final code = details.children.last as CodeBlockNode;
      expect(code.code.trim(), found.raw);
    });

    test('带状态码的：详情里是“HTTP 529: 正文”', () {
      final found = AipUpstreamErrors.classify(
        _http(529, _claudeOverloadedLine),
      )!;
      expect(found.raw, 'HTTP 529: $_claudeOverloadedLine');
      expect(found.message(), contains(_claudeOverloadedLine));
    });

    test('自动重试过：说清楚重试了几次', () {
      final found = AipUpstreamErrors.classify(_inStream(_gptOverloadedLine))!;
      expect(found.summary(retries: 2), contains('已经自动重试了 2 次还是不行'));
      expect(found.message(retries: 2), contains('已经自动重试了 2 次还是不行'));
      expect(found.summary(), isNot(contains('自动重试')));
    });

    test('原文里有反引号也关不掉详情的代码块', () {
      final found = AipUpstreamErrors.classify(
        _inStream(
          '{"error":{"type":"upstream_error","message":"overloaded ```oops``` and more"}}',
        ),
      )!;
      final doc = const BlockParser().parse(found.message());
      expect(doc.children.map((n) => n.type), ['paragraph', 'details']);
      final code = (doc.children.last as DetailsNode).children.last;
      expect((code as CodeBlockNode).code, contains('```oops``` and more'));
    });

    test('rawOf：去掉 App 自己拼的前缀', () {
      expect(
        AipUpstreamErrors.rawOf('HttpException: Provider error (x_y): msg'),
        'x_y: msg',
      );
      expect(
        AipUpstreamErrors.rawOf('HttpException: Provider error: plain'),
        'plain',
      );
      expect(
        AipUpstreamErrors.rawOf('HttpException: HTTP 503: body'),
        'HTTP 503: body',
      );
      expect(AipUpstreamErrors.rawOf('别的'), '别的');
    });

    test('等着重试时气泡里的那句话；带着这句话的重试状态不显示倒计时', () {
      expect(AipUpstreamErrors.retryingText, '模型那边繁忙，正在重试…');
      final at = DateTime(2026, 12, 8);
      final a = RetryStatus(
        attempt: 1,
        maxRetries: 2,
        retryAt: at,
        label: AipUpstreamErrors.retryingText,
      );
      final b = RetryStatus(attempt: 1, maxRetries: 2, retryAt: at);
      expect(a == b, isFalse, reason: '换了说法界面要刷新');
      expect(
        a,
        RetryStatus(
          attempt: 1,
          maxRetries: 2,
          retryAt: at,
          label: AipUpstreamErrors.retryingText,
        ),
      );
    });
  });

  group('重试的规矩', () {
    test('时间表：最多 2 次，先等 3 秒，再等 10 秒，不加随机', () {
      final o = AipUpstreamErrors.busyRetry;
      expect(o.enabled, isTrue);
      expect(o.maxRetries, 2);
      expect(o.jitter, isFalse);
      expect(backoffDelay(0, o), const Duration(seconds: 3));
      expect(backoffDelay(1, o), const Duration(seconds: 10));
    });

    Stream<String> run(
      List<List<Object>> attempts, {
      required List<int> started,
    }) => retryingStream<String>(
      options: _fast(),
      isCancelled: () => false,
      shouldRetry: AipUpstreamErrors.isBusy,
      retryEvent: (attempt, delay, error) => 'retry#${attempt + 1}',
      attemptStartEvent: () => 'again',
      holdBack: (item) => item.startsWith('usage'),
      attempt: (i) async* {
        started.add(i);
        for (final item in attempts[i]) {
          if (item is String) {
            yield item;
          } else {
            throw item;
          }
        }
      },
    );

    final busy = _inStream(_gptOverloadedLine);

    test('开头只来了用量就繁忙：重试；被放弃的那一轮什么都不留下', () async {
      final started = <int>[];
      final out = await run([
        ['usage-1', busy],
        ['usage-2', '你', '好'],
      ], started: started).toList();
      expect(started, [0, 1]);
      expect(out, ['retry#1', 'again', 'usage-2', '你', '好']);
    });

    test('一直繁忙：重试 2 次后把错误交出来，一共发了 3 次', () async {
      final started = <int>[];
      final out = <String>[];
      Object? error;
      try {
        await for (final item in run([
          [busy],
          ['usage-2', busy],
          ['usage-3', busy],
        ], started: started)) {
          out.add(item);
        }
      } catch (e) {
        error = e;
      }
      expect(started, [0, 1, 2]);
      expect(error, same(busy));
      // 最后一轮不再重试：压着的用量照常交出去
      expect(out, ['retry#1', 'again', 'retry#2', 'again', 'usage-3']);
    });

    test('已经出了内容再繁忙：不重试，内容不丢', () async {
      final started = <int>[];
      final out = <String>[];
      Object? error;
      try {
        await for (final item in run([
          ['usage-1', '只有半句，', busy],
          ['不该走到这里'],
        ], started: started)) {
          out.add(item);
        }
      } catch (e) {
        error = e;
      }
      expect(started, [0]);
      expect(out, ['usage-1', '只有半句，']);
      expect(error, same(busy));
    });

    test('限流、上游出错、余额不足：不自动重试', () async {
      for (final error in [
        _http(
          429,
          '{"error":{"code":"rate_limit_exceeded","message":"Rate limit"}}',
        ),
        _inStream(
          '{"error":{"type":"upstream_error","message":"Upstream request failed"}}',
        ),
        _http(
          403,
          '{"code":403,"reason":"INSUFFICIENT_BALANCE","message":"x"}',
        ),
      ]) {
        final started = <int>[];
        await expectLater(
          run([
            [error],
            ['不该走到这里'],
          ], started: started).toList(),
          throwsA(same(error)),
        );
        expect(started, [0], reason: '$error');
      }
    });

    test('只有用量、没有内容就正常结束：用量照常交出去', () async {
      final started = <int>[];
      final out = await run([
        ['usage-1'],
      ], started: started).toList();
      expect(out, ['usage-1']);
    });
  });

  group('真的发请求（正式地址，连接改接到本机的假网关）', () {
    late FakeGateway gw;
    late HttpServer server;
    late http.Client fake;
    late SettingsProvider settings;
    HttpOverrides? previous;
    // 假网关对每一次对话请求依次怎么回答；用完了就一直用最后一个
    var replies = <_Reply>[];
    var requests = 0;

    setUp(() async {
      gw = FakeGateway();
      fake = gw.client();
      replies = <_Reply>[];
      requests = 0;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decodeStream(req);
        final res = req.response;
        final path = req.uri.path;
        if (path == '/v1/messages' || path == '/v1/chat/completions') {
          final reply =
              replies[requests < replies.length
                  ? requests
                  : replies.length - 1];
          requests++;
          res.statusCode = reply.status;
          res.headers.contentType = reply.status == 200
              ? ContentType('text', 'event-stream', charset: 'utf-8')
              : ContentType.json;
          res.add(utf8.encode(reply.body));
          await res.close();
          return;
        }
        final headers = <String, String>{};
        req.headers.forEach((k, v) => headers[k.toLowerCase()] = v.join(','));
        final forwarded =
            http.Request(
                req.method,
                Uri.parse('https://${req.headers.host}${req.uri}'),
              )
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
      AipNetworkGuard.debugGatewayConnector = (url) =>
          Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
      AipUpstreamErrors.debugBusyRetry = _fast();

      final session = AipSession(
        store: MemoryAipSecureStore(),
        deviceModel: () async => 'Pixel 9',
      );
      AipSession.instance = session;
      await session.login(gw.email, gw.password);
      settings = SettingsProvider(
        (await createBusinessTestHarness()).preferences,
      );
      await settings.loaded;
      await AipProviderSync.refresh(settings);
      // 默认设置：用户没有自己打开“自动重试”
      expect(AutoRetryConfig.current.enabled, isFalse);
    });

    tearDown(() async {
      AipUpstreamErrors.debugBusyRetry = null;
      AipNetworkGuard.debugGatewayConnector = null;
      HttpOverrides.global = previous;
      settings.dispose();
      await server.close(force: true);
    });

    Future<({List<StreamChunk> chunks, String text, Object? error})> chat(
      String provider,
      String model,
    ) async {
      final chunks = <StreamChunk>[];
      final text = StringBuffer();
      Object? error;
      try {
        await for (final chunk in ChatApiService.sendMessageStream(
          config: settings.getProviderConfig(provider),
          modelId: model,
          messages: const [
            {'role': 'user', 'content': '你好'},
          ],
        )) {
          chunks.add(chunk);
          if (chunk is TextDelta) text.write(chunk.text);
        }
      } catch (e) {
        error = e;
      }
      return (chunks: chunks, text: text.toString(), error: error);
    }

    test('GPT：第一次流里一行 overloaded（HTTP 200），自动重试后答出来了', () async {
      replies = [(status: 200, body: _gptBusy), (status: 200, body: _gptOk)];
      final r = await chat('GPT', 'gpt-6.1-sol');
      expect(r.error, isNull);
      expect(r.text, '你好，我是 GPT。');
      expect(requests, 2);
      final pending = r.chunks.whereType<RetryPending>().toList();
      expect(pending, hasLength(1));
      expect(pending.single.attempt, 1);
      expect(pending.single.maxRetries, 2);
      expect(pending.single.label, '模型那边繁忙，正在重试…');
      expect(r.chunks.whereType<RetryAttemptStart>(), hasLength(1));
      // 重试之前什么内容都没有交出去
      expect(r.chunks.first, isA<RetryPending>());
    });

    test('Claude：先是开头带用量的流里 overloaded，再是 HTTP 529，第三次才成：重试 2 次', () async {
      replies = [
        (status: 200, body: _claudeBusyAfterStart),
        (status: 529, body: _claudeOverloadedLine),
        (status: 200, body: _claudeOk),
      ];
      final r = await chat('Claude', 'claude-opus-5-5');
      expect(r.error, isNull);
      expect(r.text, '你好！');
      expect(requests, 3);
      final pending = r.chunks.whereType<RetryPending>().toList();
      expect(pending.map((p) => p.attempt), [1, 2]);
      expect(pending.map((p) => p.delay.inMilliseconds), [30, 60]);
      // 被放弃的两轮没有留下用量：第一块就是“正在重试”
      expect(r.chunks.first, isA<RetryPending>());
      final firstUsage = r.chunks.indexWhere((c) => c is Usage);
      final lastStart = r.chunks.lastIndexWhere((c) => c is RetryAttemptStart);
      expect(firstUsage, greaterThan(lastStart));
    });

    test('一直繁忙：一共发 3 次，最后给人话（说明重试过 2 次），原文在详情里', () async {
      replies = [(status: 200, body: _gptBusy)];
      final r = await chat('GPT', 'gpt-6.1-sol');
      expect(requests, 3);
      expect(r.text, isEmpty);
      expect(r.chunks.whereType<RetryPending>(), hasLength(2));
      final found = AipUpstreamErrors.classify(r.error!)!;
      expect(found.kind, AipUpstreamKind.busy);
      final message = found.message(retries: 2);
      expect(message, startsWith('模型那边暂时繁忙（503 / 过载），已经自动重试了 2 次还是不行。'));
      expect(message, contains('Our servers are currently overloaded'));
      expect(message.contains('Provider error'), isFalse);
      expect(message.contains('HttpException'), isFalse);
    });

    test('已经出了半句再繁忙：不重试，只发 1 次，半句还在', () async {
      replies = [
        (status: 200, body: _claudeBusyAfterText),
        (status: 200, body: _claudeOk),
      ];
      final r = await chat('Claude', 'claude-opus-5-5');
      expect(requests, 1);
      expect(r.text, '只有半句，');
      expect(r.chunks.whereType<RetryPending>(), isEmpty);
      expect(AipUpstreamErrors.isBusy(r.error!), isTrue);
    });

    test('限流（429）不自动重试：只发 1 次，给限流的人话', () async {
      replies = [
        (
          status: 429,
          body:
              '{"type":"error","error":{"type":"rate_limit_error","message":"Too many requests"}}',
        ),
      ];
      final r = await chat('Claude', 'claude-opus-5-5');
      expect(requests, 1);
      expect(r.chunks.whereType<RetryPending>(), isEmpty);
      final found = AipUpstreamErrors.classify(r.error!)!;
      expect(found.kind, AipUpstreamKind.rateLimited);
      expect(found.raw, startsWith('HTTP 429: '));
    });

    test('余额不足不重试，也不被换成“繁忙”：照旧是充值的说明', () async {
      replies = [
        (
          status: 403,
          body: '{"code":403,"reason":"INSUFFICIENT_BALANCE","message":"余额不足"}',
        ),
      ];
      final r = await chat('Claude', 'claude-opus-5-5');
      expect(requests, 1);
      expect(AipUpstreamErrors.classify(r.error!), isNull);
      expect(r.error.toString(), contains('余额'));
    });
  });
}
