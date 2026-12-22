// 问题 1（0.2.4）：回复要边生成边显示。
// 本机 127.0.0.1 起一个假的 SSE 服务（Claude /v1/messages、GPT /v1/chat/completions），
// 每隔几十毫秒发一个 delta，看请求层是不是在流结束之前就逐块交出内容。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/chat_input_data.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/mcp_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/mcp/mcp_tool_service.dart';
import 'package:Kelivo/features/home/controllers/home_page_controller.dart';
import 'package:Kelivo/features/home/controllers/scroll_controller.dart';
import 'package:Kelivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Kelivo/features/home/services/tool_approval_service.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const _gap = Duration(milliseconds: 120);
const _pieces = ['一', '二', '三', '四', '五', '六'];

String _claudeEvent(String event, Map<String, dynamic> data) =>
    'event: $event\ndata: ${jsonEncode(data)}\n\n';

List<String> _claudeHead() => [
  _claudeEvent('message_start', {
    'type': 'message_start',
    'message': {
      'id': 'msg_1',
      'type': 'message',
      'role': 'assistant',
      'model': 'claude-opus-5-5',
      'content': [],
      'usage': {'input_tokens': 12, 'output_tokens': 1},
    },
  }),
  _claudeEvent('content_block_start', {
    'type': 'content_block_start',
    'index': 0,
    'content_block': {'type': 'text', 'text': ''},
  }),
];

String _claudeDelta(String text) => _claudeEvent('content_block_delta', {
  'type': 'content_block_delta',
  'index': 0,
  'delta': {'type': 'text_delta', 'text': text},
});

List<String> _claudeTail() => [
  _claudeEvent('content_block_stop', {
    'type': 'content_block_stop',
    'index': 0,
  }),
  _claudeEvent('message_delta', {
    'type': 'message_delta',
    'delta': {'stop_reason': 'end_turn'},
    'usage': {'output_tokens': 20},
  }),
  _claudeEvent('message_stop', {'type': 'message_stop'}),
];

String _gptDelta(String text) =>
    'data: ${jsonEncode({
      'id': 'c1',
      'object': 'chat.completion.chunk',
      'model': 'gpt-6.1-sol',
      'choices': [
        {
          'index': 0,
          'delta': {'content': text},
          'finish_reason': null,
        },
      ],
    })}\n\n';

List<String> _gptTail() => [
  'data: ${jsonEncode({
    'id': 'c1',
    'object': 'chat.completion.chunk',
    'model': 'gpt-6.1-sol',
    'choices': [
      {'index': 0, 'delta': {}, 'finish_reason': 'stop'},
    ],
    'usage': {'prompt_tokens': 10, 'completion_tokens': 6, 'total_tokens': 16},
  })}\n\n',
  'data: [DONE]\n\n',
];

/// 假服务：收到请求后按 [_gap] 一段一段写出去，每段都 flush。
class _SseServer {
  _SseServer._(this._server);
  final HttpServer _server;
  final List<Map<String, dynamic>> bodies = <Map<String, dynamic>>[];
  final List<Map<String, String>> headers = <Map<String, String>>[];
  bool gzipFlush = false;

  int get port => _server.port;

  static Future<_SseServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final s = _SseServer._(server);
    server.autoCompress = false;
    server.listen(s._handle);
    return s;
  }

  Future<void> _handle(HttpRequest req) async {
    final body = await utf8.decoder.bind(req).join();
    bodies.add(jsonDecode(body) as Map<String, dynamic>);
    final h = <String, String>{};
    req.headers.forEach((k, v) => h[k] = v.join(','));
    headers.add(h);
    final isClaude = req.uri.path.endsWith('/messages');
    final frames = isClaude
        ? [
            ..._claudeHead(),
            for (final p in _pieces) _claudeDelta(p),
            ..._claudeTail(),
          ]
        : [for (final p in _pieces) _gptDelta(p), ..._gptTail()];
    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType = ContentType(
      'text',
      'event-stream',
      charset: 'utf-8',
    );
    res.headers.set('cache-control', 'no-cache');
    res.bufferOutput = false;
    if (gzipFlush) {
      // 服务器无视 identity 硬要压缩、但每段之后 sync flush（nginx 在不缓冲时的做法）
      res.headers.set('content-encoding', 'gzip');
      final filter = RawZLibFilter.deflateFilter(gzip: true);
      for (final f in frames) {
        final bytes = utf8.encode(f);
        filter.process(bytes, 0, bytes.length);
        List<int>? out;
        while ((out = filter.processed(flush: true)) != null) {
          if (out!.isNotEmpty) res.add(out);
        }
        await res.flush();
        await Future<void>.delayed(_gap);
      }
      List<int>? out;
      while ((out = filter.processed(end: true)) != null) {
        if (out!.isNotEmpty) res.add(out);
      }
      await res.close();
      return;
    }
    for (final f in frames) {
      res.write(f);
      await res.flush();
      await Future<void>.delayed(_gap);
    }
    await res.close();
  }

  Future<void> close() => _server.close(force: true);
}

ProviderConfig _claude(int port) => ProviderConfig(
  id: 'Claude',
  name: 'Claude',
  enabled: true,
  apiKey: 'sk-test',
  baseUrl: 'http://127.0.0.1:$port/v1',
  providerType: ProviderKind.claude,
);

ProviderConfig _gpt(int port) => ProviderConfig(
  id: 'GPT',
  name: 'GPT',
  enabled: true,
  apiKey: 'sk-test',
  baseUrl: 'http://127.0.0.1:$port/v1',
  providerType: ProviderKind.openai,
  chatPath: '/chat/completions',
  useResponseApi: false,
);

/// 0.2.12：Grok 走和 GPT 一样的 OpenAI 兼容 /chat/completions 流式。
ProviderConfig _grok(int port) => ProviderConfig(
  id: 'Grok',
  name: 'Grok',
  enabled: true,
  apiKey: 'sk-test',
  baseUrl: 'http://127.0.0.1:$port/v1',
  providerType: ProviderKind.openai,
  chatPath: '/chat/completions',
  useResponseApi: false,
);

/// 收流：记下每块正文到达的时刻。
Future<List<(Duration, String)>> _collect(
  ProviderConfig config,
  String model,
) async {
  final sw = Stopwatch()..start();
  final got = <(Duration, String)>[];
  await for (final chunk in ChatApiService.sendMessageStream(
    config: config,
    modelId: model,
    messages: const [
      {'role': 'user', 'content': '数数'},
    ],
  )) {
    if (chunk is TextDelta && chunk.text.isNotEmpty) {
      got.add((sw.elapsed, chunk.text));
    }
  }
  return got;
}

void _expectIncremental(List<(Duration, String)> got) {
  expect(got.map((e) => e.$2).join(), _pieces.join());
  // 逐块到：第一块和最后一块之间至少隔了（块数 - 1）个间隔的大半
  final spread = got.last.$1 - got.first.$1;
  expect(
    spread,
    greaterThan(_gap * ((_pieces.length - 1) * 0.6)),
    reason: '正文是一次性到齐的：${got.map((e) => e.$1.inMilliseconds).toList()}',
  );
  expect(got.length, greaterThanOrEqualTo(_pieces.length));
}

void _requestLayer() {
  late _SseServer server;
  HttpOverrides? previous;
  setUp(() async {
    // 测试框架默认把所有 HTTP 请求拦成 400；这一组要真的连本机的假服务
    previous = HttpOverrides.current;
    HttpOverrides.global = null;
    server = await _SseServer.start();
  });
  tearDown(() async {
    HttpOverrides.global = previous;
    await server.close();
  });

  test('Claude（/v1/messages）：正文逐块到，不等整段', () async {
    final got = await _collect(_claude(server.port), 'claude-opus-5-5');
    _expectIncremental(got);
    expect(server.bodies.single['stream'], isTrue);
    expect(server.headers.single['accept'], contains('text/event-stream'));
  });

  test('GPT（/v1/chat/completions）：正文逐块到，不等整段', () async {
    final got = await _collect(_gpt(server.port), 'gpt-6.1-sol');
    _expectIncremental(got);
    expect(server.bodies.single['stream'], isTrue);
    expect(server.headers.single['accept'], contains('text/event-stream'));
  });

  test('Grok（/v1/chat/completions）：正文逐块到，不等整段', () async {
    final got = await _collect(_grok(server.port), 'grok-4.7');
    _expectIncremental(got);
    expect(server.bodies.single['stream'], isTrue);
    expect(server.bodies.single['model'], 'grok-4.7');
    expect(server.headers.single['accept'], contains('text/event-stream'));
  });

  test('服务器硬要 gzip（每段 sync flush）：客户端照样逐块解出来', () async {
    server.gzipFlush = true;
    _expectIncremental(await _collect(_claude(server.port), 'claude-opus-5-5'));
    _expectIncremental(await _collect(_gpt(server.port), 'gpt-6.1-sol'));
  });

  test('请求头：要求不压缩（Accept-Encoding: identity）', () async {
    await _collect(_claude(server.port), 'claude-opus-5-5');
    expect(server.headers.single['accept-encoding'], 'identity');
  });
}

// ---------------------------------------------------------------------------
// 界面这一层：真的 HomePageController + 真数据库 + 假网关（127.0.0.1），
// 回答先发一半、卡住，看卡住期间界面用的流式内容里是不是已经有这一半。
// ---------------------------------------------------------------------------

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

class _ControllerHarness extends StatefulWidget {
  const _ControllerHarness({required this.onCreated});
  final ValueChanged<HomePageController> onCreated;
  @override
  State<_ControllerHarness> createState() => _ControllerHarnessState();
}

class _ControllerHarnessState extends State<_ControllerHarness>
    with TickerProviderStateMixin {
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _inputBarKey = GlobalKey();
  final _inputFocus = FocusNode();
  final _inputController = TextEditingController();
  final _mediaController = ChatInputBarController();
  final _scrollController = ChatAutoFollowScrollController();
  late final HomePageController _controller;

  @override
  void initState() {
    super.initState();
    _controller = HomePageController(
      context: context,
      vsync: this,
      scaffoldKey: _scaffoldKey,
      inputBarKey: _inputBarKey,
      inputFocus: _inputFocus,
      inputController: _inputController,
      mediaController: _mediaController,
      scrollController: _scrollController,
    );
    widget.onCreated(_controller);
  }

  @override
  void dispose() {
    _controller.dispose();
    _inputFocus.dispose();
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(key: _scaffoldKey);
}

void _uiLayer() {
  late Directory directory;
  late PathProviderPlatform previousPaths;
  late ChatDatabaseRepository repository;
  late ChatService chatService;
  late HttpServer server;
  late FakeGateway gw;
  late http.Client fake;
  late SettingsProvider settings;
  late AssistantProvider assistantProvider;
  HttpOverrides? previousOverrides;
  late Completer<void> gate;
  // 每个流式回答：先发的几段、卡住、剩下的几段
  final half = <String>['今天', '天气'];
  final rest = <String>['不错。', '适合出门。'];

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('aip_stream_');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.path);
    repository = ChatDatabaseRepository.open(
      file: File('${directory.path}/kelivo.db'),
    );
    await repository.ensureReady();
    chatService = ChatService(existingRepository: repository);
    await chatService.init();
    gate = Completer<void>();
    gw = FakeGateway();
    fake = gw.client();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final String raw;
      try {
        raw = await utf8.decodeStream(req);
      } catch (_) {
        return; // 用例收尾时假网关被强行关掉，这次请求体没读完：不算用例的错
      }
      final res = req.response;
      final path = req.uri.path;
      if (path == '/v1/messages' || path == '/v1/chat/completions') {
        final isClaude = path == '/v1/messages';
        final body = jsonDecode(raw) as Map<String, dynamic>;
        if (body['stream'] != true) {
          // 起标题之类的非流式请求：给个空的结果
          res.statusCode = 400;
          res.headers.contentType = ContentType.json;
          res.add(utf8.encode('{"error":{"message":"no"}}'));
          await res.close();
          return;
        }
        try {
          res.bufferOutput = false;
          res.headers.contentType = ContentType('text', 'event-stream');
          final head = isClaude
              ? [..._claudeHead(), for (final p in half) _claudeDelta(p)]
              : [for (final p in half) _gptDelta(p)];
          final tail = isClaude
              ? [for (final p in rest) _claudeDelta(p), ..._claudeTail()]
              : [for (final p in rest) _gptDelta(p), ..._gptTail()];
          for (final f in head) {
            res.add(utf8.encode(f));
            await res.flush();
            await Future<void>.delayed(const Duration(milliseconds: 30));
          }
          await gate.future;
          for (final f in tail) {
            res.add(utf8.encode(f));
            await res.flush();
          }
          await res.close();
        } catch (_) {}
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
            ..body = raw;
      final r = await http.Response.fromStream(await fake.send(forwarded));
      res.statusCode = r.statusCode;
      res.headers.contentType = ContentType.json;
      res.add(r.bodyBytes);
      await res.close();
    });
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = AipHttpOverrides();
    AipNetworkGuard.debugGatewayConnector = (url) =>
        Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
  });

  tearDown(() async {
    if (!gate.isCompleted) gate.complete();
    AipNetworkGuard.debugGatewayConnector = null;
    HttpOverrides.global = previousOverrides;
    PathProviderPlatform.instance = previousPaths;
    try {
      await server.close(force: true);
    } catch (_) {}
    try {
      await chatService.close().timeout(const Duration(seconds: 10));
    } catch (_) {}
    try {
      await repository.close().timeout(const Duration(seconds: 10));
    } catch (_) {}
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
    } catch (_) {}
  });

  Future<HomePageController> pumpHarness(WidgetTester tester) async {
    HomePageController? controller;
    await tester.runAsync(() async {
      final session = AipSession(
        store: MemoryAipSecureStore(),
        deviceModel: () async => 'Pixel 9',
      );
      AipSession.instance = session;
      await session.login(gw.email, gw.password);
      final prefs = createBusinessTestPreferences();
      await prefs.load();
      settings = SettingsProvider(prefs);
      await settings.loaded;
      await AipProviderSync.refresh(settings);
      final assistantPrefs = createBusinessTestPreferences();
      await assistantPrefs.load();
      assistantProvider = AssistantProvider(preferences: assistantPrefs);
      await assistantProvider.loaded;
    });
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider<ChatService>.value(value: chatService),
          ChangeNotifierProvider<AssistantProvider>.value(
            value: assistantProvider,
          ),
          ChangeNotifierProvider<McpProvider>(
            create: (_) =>
                McpProvider(preferences: createBusinessTestPreferences()),
          ),
          ChangeNotifierProvider<McpToolService>(
            create: (_) => McpToolService(),
          ),
          ChangeNotifierProvider<ToolApprovalService>(
            create: (_) => ToolApprovalService(),
          ),
          ChangeNotifierProvider<AskUserInteractionService>(
            create: (_) => AskUserInteractionService(),
          ),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: _ControllerHarness(onCreated: (value) => controller = value),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    addTearDown(settings.dispose);
    addTearDown(assistantProvider.dispose);
    return controller!;
  }

  Future<void> waitFor(bool Function() condition, String what) async {
    for (var i = 0; i < 300; i++) {
      if (condition()) return;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    fail('等了 12 秒还没等到：$what');
  }

  testWidgets('开着对比：两路回答都在没完的时候显示出前一半', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await chatService.createConversation(
        title: '新对话',
        assistantId: assistantProvider.currentAssistantId,
      );
      await controller.chatController.setCurrentConversationAndLoad(convo);
      await controller.setComparePartner((
        providerKey: AipConfig.gptProviderKey,
        modelId: 'gpt-6.1-sol',
      ));
      unawaited(controller.sendMessage(const ChatInputData(text: '天气怎么样')));
      await waitFor(
        () => controller.streamingMessageIds.length == 2,
        '两路都开始流式回答',
      );
      final ids = controller.streamingMessageIds.toList();
      for (final id in ids) {
        await waitFor(
          () =>
              controller.streamingContentNotifier
                  .getNotifier(id)
                  .value
                  .content ==
              half.join(),
          '$id 的前一半显示出来',
        );
      }
      expect(gate.isCompleted, isFalse);
      gate.complete();
      await waitFor(() => controller.streamingMessageIds.isEmpty, '两路都结束');
    });
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
  });

  for (final claude in [true, false]) {
    final name = claude ? 'Claude' : 'GPT';
    testWidgets('$name：回答还没完时，界面上已经显示出前一半（不是整段到齐才出来）', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        final convo = await chatService.createConversation(
          title: '新对话',
          assistantId: assistantProvider.currentAssistantId,
        );
        await controller.chatController.setCurrentConversationAndLoad(convo);
        if (!claude) {
          await controller.setConversationModel(
            providerKey: AipConfig.gptProviderKey,
            modelId: 'gpt-6.1-sol',
          );
        }
        unawaited(controller.sendMessage(const ChatInputData(text: '天气怎么样')));
        await waitFor(
          () => controller.streamingMessageIds.isNotEmpty,
          '开始流式回答',
        );
        final id = controller.streamingMessageIds.first;
        String shown() =>
            controller.streamingContentNotifier.getNotifier(id).value.content;
        // 卡在一半：界面用的内容里已经有前一半（打字机效果会一点点放出来）
        await waitFor(() => shown() == half.join(), '前一半显示出来');
        expect(gate.isCompleted, isFalse);
        expect(controller.streamingMessageIds, contains(id));
        gate.complete();
        await waitFor(() => controller.streamingMessageIds.isEmpty, '回答结束');
        final replies = [
          for (final m in await chatService.loadMessages(convo.id))
            if (m.role == 'assistant') m,
        ];
        expect(replies.single.content, [...half, ...rest].join());
      });
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  group('请求层', _requestLayer);
  group('界面层', _uiLayer);
}
