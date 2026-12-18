// “同时问两个模型”整条链路：真的数据库 + 真的发送流程，网络改接到本机的假网关
// （地址和正式版一样是 https://claude-gpt.cc/...，除网关以外的连接都会让测试失败）。
//
// 看的是：
//   - 开着对比发一句：两个请求同时发出去；两个回答存成同一条消息的两个版本、各带模型名；
//   - 当前显示的那个是下一句的上文，切到另一个后上文跟着变；模式开着时下一句仍然两个一起答；
//   - 一个失败不影响另一个，失败的可以单独重试；停止 = 两个都停；
//   - 起标题一个对话一轮只发一次；
//   - 开关只对当前对话生效；两个单句入口（回答下方“对比”、长按发送键）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/aip/aip_compare.dart';
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/chat_input_data.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/mcp_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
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
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const AipModelRef _claude = (
  providerKey: AipConfig.claudeProviderKey,
  modelId: 'claude-opus-5-5',
);
const AipModelRef _gpt = (
  providerKey: AipConfig.gptProviderKey,
  modelId: 'gpt-6.1-sol',
);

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

/// 排查用：把每一步打出来（平时关着）。
const _trace = bool.fromEnvironment('AIP_COMPARE_TRACE');
void _step(String what) {
  // ignore: avoid_print
  if (_trace) print('[compare-flow] $what');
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

/// Claude 的流：开头（到第一段文字）和结尾分开，中间可以卡住。
({String head, String tail}) _claudeStream(String text) {
  final cut = text.length ~/ 2;
  return (
    head: _sse([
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
          'content_block': {'type': 'text', 'text': ''},
        },
      ),
      (
        'content_block_delta',
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'text_delta', 'text': text.substring(0, cut)},
        },
      ),
    ]),
    tail: _sse([
      (
        'content_block_delta',
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'text_delta', 'text': text.substring(cut)},
        },
      ),
      ('content_block_stop', {'type': 'content_block_stop', 'index': 0}),
      (
        'message_delta',
        {
          'type': 'message_delta',
          'delta': {'stop_reason': 'end_turn', 'stop_sequence': null},
          'usage': {'output_tokens': 20},
        },
      ),
      ('message_stop', {'type': 'message_stop'}),
    ]),
  );
}

Map<String, dynamic> _chunk(Map<String, dynamic> delta, {String? finish}) => {
  'id': 'chatcmpl-1',
  'object': 'chat.completion.chunk',
  'model': 'gpt-6.1-sol',
  'choices': [
    {'index': 0, 'delta': delta, 'finish_reason': finish},
  ],
};

({String head, String tail}) _gptStream(String text) {
  final cut = text.length ~/ 2;
  return (
    head: _sse([
      (null, _chunk({'role': 'assistant', 'content': ''})),
      (null, _chunk({'content': text.substring(0, cut)})),
    ]),
    tail: _sse([
      (null, _chunk({'content': text.substring(cut)})),
      (null, _chunk(<String, dynamic>{}, finish: 'stop')),
    ], done: true),
  );
}

/// 用例结束前把界面上的收尾（报错提示条的动画和自动消失）走完，
/// 否则测试框架会报“界面销毁时还有动画在跑”。
void _flowTest(
  String description,
  Future<void> Function(WidgetTester tester) body,
) => testWidgets(description, (tester) async {
  await body(tester);
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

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

  // 假网关收到的对话请求（流式的 = 回答；非流式的 = 起标题）
  final answers = <({bool claude, Map<String, dynamic> body})>[];
  final titles = <({bool claude, Map<String, dynamic> body})>[];
  // 假网关怎么答
  var claudeText = 'Claude 的回答';
  var gptText = 'GPT 的回答';
  var claudeStatus = 200;
  var gptStatus = 200;
  Completer<void>? claudeGate;
  Completer<void>? gptGate;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('aip_compare_');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.path);
    repository = ChatDatabaseRepository.open(
      file: File('${directory.path}/kelivo.db'),
    );
    await repository.ensureReady();
    chatService = ChatService(existingRepository: repository);
    await chatService.init();
    answers.clear();
    titles.clear();
    claudeText = 'Claude 的回答';
    gptText = 'GPT 的回答';
    claudeStatus = 200;
    gptStatus = 200;
    claudeGate = null;
    gptGate = null;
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
          // 起标题
          titles.add((claude: isClaude, body: body));
          res.headers.contentType = ContentType.json;
          res.add(
            utf8.encode(
              jsonEncode(
                isClaude
                    ? {
                        'id': 'msg_t',
                        'type': 'message',
                        'role': 'assistant',
                        'model': 'claude-opus-5-5',
                        'content': [
                          {'type': 'text', 'text': '请假邮件'},
                        ],
                        'stop_reason': 'end_turn',
                        'usage': {'input_tokens': 9, 'output_tokens': 4},
                      }
                    : {
                        'id': 'chatcmpl-t',
                        'object': 'chat.completion',
                        'choices': [
                          {
                            'index': 0,
                            'message': {'role': 'assistant', 'content': '请假邮件'},
                            'finish_reason': 'stop',
                          },
                        ],
                      },
              ),
            ),
          );
          await res.close();
          return;
        }
        expect(req.headers.value('accept-encoding'), 'identity');
        answers.add((claude: isClaude, body: body));
        final status = isClaude ? claudeStatus : gptStatus;
        if (status != 200) {
          res.statusCode = status;
          res.headers.contentType = ContentType.json;
          res.add(
            utf8.encode(
              jsonEncode({
                'error': {
                  'type': 'invalid_request_error',
                  'message': '这个模型暂时用不了',
                },
              }),
            ),
          );
          await res.close();
          return;
        }
        final stream = isClaude
            ? _claudeStream(claudeText)
            : _gptStream(gptText);
        final gate = isClaude ? claudeGate : gptGate;
        try {
          res.bufferOutput = false;
          res.headers.contentType = ContentType('text', 'event-stream');
          res.add(utf8.encode(stream.head));
          await res.flush();
          if (gate != null) await gate.future;
          res.add(utf8.encode(stream.tail));
          await res.close();
        } catch (_) {
          // 客户端已经停掉了这次请求
        }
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
    // 还卡着的流放掉，免得假网关关不上
    if (claudeGate != null && !claudeGate!.isCompleted) claudeGate!.complete();
    if (gptGate != null && !gptGate!.isCompleted) gptGate!.complete();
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
      // 建议问题、摘要这些顺带的请求关掉，只看回答和标题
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

  Future<Conversation> open(HomePageController controller) async {
    final convo = await chatService.createConversation(
      title: '新对话',
      assistantId: assistantProvider.currentAssistantId,
    );
    await controller.chatController.setCurrentConversationAndLoad(convo);
    return convo;
  }

  bool idle(HomePageController controller, String id) =>
      !controller.chatController.isConversationLoading(id) &&
      controller.debugViewModel.streamingMessageIds.isEmpty;

  Future<void> send(
    HomePageController controller,
    Conversation convo,
    String text,
  ) async {
    _step('send $text');
    await controller.sendMessage(ChatInputData(text: text));
    _step('sent, waiting');
    await waitFor(() => idle(controller, convo.id), '“$text”的回答结束');
    _step('idle');
  }

  /// 相当于在界面上点了某个标签：选中这个版本，时间线重新读一遍。
  /// （ChatController 自己排队切换用的 Future 是在测试的假时钟里建的，真异步里等不到，
  /// 所以这里直接改选中的版本再重新读对话。）
  Future<void> showVersion(
    HomePageController controller,
    ChatMessage message,
  ) async {
    await chatService.setSelectedVersion(
      message.conversationId,
      message.groupId ?? message.id,
      message.version,
    );
    await controller.chatController.setCurrentConversationAndLoad(
      chatService.getConversation(message.conversationId),
    );
  }

  /// 这个对话里的全部回答（所有版本），按落库顺序。
  Future<List<ChatMessage>> replies(String conversationId) async => [
    for (final m in await chatService.loadMessages(conversationId))
      if (m.role == 'assistant') m,
  ];

  String sent(Map<String, dynamic> body) =>
      jsonEncode(body['messages'] ?? body['input']);

  _flowTest('开着对比发一句：两个请求都发出去，两个回答是同一条消息的两个版本、各带模型名，标题只起一次', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      expect(controller.comparePartner, isNull, reason: '新对话默认是关的');
      await controller.setComparePartner(_gpt);
      expect(controller.comparePartner, _gpt);

      await send(controller, convo, '帮我写一封请假邮件');

      expect(answers, hasLength(2));
      expect(answers.where((a) => a.claude), hasLength(1));
      expect(answers.where((a) => !a.claude), hasLength(1));
      expect(
        answers.firstWhere((a) => a.claude).body['model'],
        'claude-opus-5-5',
      );
      expect(answers.firstWhere((a) => !a.claude).body['model'], 'gpt-6.1-sol');
      for (final a in answers) {
        expect(sent(a.body), contains('帮我写一封请假邮件'));
      }

      final all = await replies(convo.id);
      expect(all, hasLength(2));
      final byModel = {for (final m in all) m.modelId: m};
      final claude = byModel['claude-opus-5-5']!;
      final gpt = byModel['gpt-6.1-sol']!;
      expect(claude.providerId, AipConfig.claudeProviderKey);
      expect(gpt.providerId, AipConfig.gptProviderKey);
      expect(claude.groupId ?? claude.id, gpt.groupId ?? gpt.id);
      expect(claude.version, 0);
      expect(gpt.version, 1);
      expect(claude.content, 'Claude 的回答');
      expect(gpt.content, 'GPT 的回答');
      expect(claude.isStreaming, isFalse);
      expect(gpt.isStreaming, isFalse);

      // 默认显示主模型（Claude）的回答；时间线上这个位置只有一条
      final group = claude.groupId ?? claude.id;
      expect(chatService.getVersionSelections(convo.id)[group], 0);
      final shown = controller.chatController.collapsedMessages;
      expect(shown.map((m) => m.role), ['user', 'assistant']);
      expect(shown.last.id, claude.id);
      // 界面拿到的版本表头带着模型，能排出两个标签
      final tabs = AipCompare.tabsFor(
        controller.chatController.groupedMessages[group]!,
        selectedVersion: 0,
      );
      expect(tabs.map((t) => t.modelId), ['claude-opus-5-5', 'gpt-6.1-sol']);
      expect(tabs.first.selected, isTrue);

      // 标题：一个对话一轮只起一次
      await waitFor(() => titles.isNotEmpty, '起标题的请求');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(titles, hasLength(1));
      await waitFor(
        () => chatService.getConversation(convo.id)!.title == '请假邮件',
        '标题被改掉',
      );
      // 对话列表里能看出这个对话有对比
      expect(AipCompare.wasUsed(chatService.getConversation(convo.id)), isTrue);
      expect(AipNetworkGuard.blockedHosts, isEmpty);
    });
  });

  _flowTest('接着聊：两路的上文都是当前显示的那个回答；切到另一个，上文跟着变；模式开着下一句仍然两个一起答', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      await controller.setComparePartner(_gpt);

      claudeText = 'Claude 第一轮的回答';
      gptText = 'GPT 第一轮的回答';
      await send(controller, convo, '第一个问题');

      // 第二轮：显示的是 Claude 的 → 两路的上文都是 Claude 第一轮的回答
      answers.clear();
      claudeText = 'Claude 第二轮的回答';
      gptText = 'GPT 第二轮的回答';
      await send(controller, convo, '第二个问题');
      expect(answers, hasLength(2), reason: '模式开着，下一句仍然两个一起答');
      for (final a in answers) {
        final text = sent(a.body);
        expect(text, contains('Claude 第一轮的回答'));
        expect(text, isNot(contains('GPT 第一轮的回答')));
        expect(text, contains('第二个问题'));
      }

      // 把第二轮切到 GPT 的回答（另一个留着，随时能切回）
      final second = (await replies(
        convo.id,
      )).where((m) => m.content.contains('第二轮')).toList();
      _step('replies loaded ${second.length}');
      expect(second, hasLength(2));
      final gptSecond = second.firstWhere((m) => m.modelId == 'gpt-6.1-sol');
      await showVersion(controller, gptSecond);
      _step('version selected');
      expect(controller.chatController.collapsedMessages.last.id, gptSecond.id);

      answers.clear();
      claudeText = 'Claude 第三轮的回答';
      gptText = 'GPT 第三轮的回答';
      await send(controller, convo, '第三个问题');
      expect(answers, hasLength(2));
      for (final a in answers) {
        final text = sent(a.body);
        expect(text, contains('Claude 第一轮的回答'));
        expect(text, contains('GPT 第二轮的回答'), reason: '选中的那个是上文');
        expect(text, isNot(contains('Claude 第二轮的回答')));
        expect(text, isNot(contains('GPT 第一轮的回答')));
      }
      // 没被选中的回答都还在
      expect(await replies(convo.id), hasLength(6));
    });
  });

  _flowTest('同时流式：一个先写完时对话还在生成、标题还没起；另一个写完才收尾', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      await controller.setComparePartner(_gpt);
      claudeGate = Completer<void>();
      gptGate = Completer<void>();

      await controller.sendMessage(ChatInputData(text: '帮我写一封请假邮件'));
      await waitFor(() => answers.length == 2, '两个请求都到了假网关');
      final vm = controller.debugViewModel;
      expect(vm.streamingMessageIds, hasLength(2), reason: '两路同时在写');
      // Keep both responses open until each lane publishes its first delta.
      await waitFor(
        () => vm.streamingMessageIds.every(
          (id) => controller.streamingContentNotifier
              .getNotifier(id)
              .value
              .content
              .isNotEmpty,
        ),
        '首段在收到结束事件之前就要交给界面',
      );
      expect(vm.streamingMessageIds, hasLength(2));
      expect(controller.chatController.isConversationLoading(convo.id), isTrue);

      // GPT 先写完
      gptGate!.complete();
      await waitFor(() => vm.streamingMessageIds.length == 1, 'GPT 写完');
      expect(controller.chatController.isConversationLoading(convo.id), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(titles, isEmpty, reason: '另一个还在写，先不起标题');
      final gpt = (await replies(
        convo.id,
      )).firstWhere((m) => m.modelId == 'gpt-6.1-sol');
      expect(gpt.isStreaming, isFalse);
      expect(gpt.content, 'GPT 的回答');
      // 正在看的还是 Claude 那个（不自动跳）
      expect(
        controller.chatController.collapsedMessages.last.modelId,
        'claude-opus-5-5',
      );

      claudeGate!.complete();
      await waitFor(() => idle(controller, convo.id), 'Claude 写完');
      await waitFor(() => titles.isNotEmpty, '起标题');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(titles, hasLength(1));
      final all = await replies(convo.id);
      expect(all.map((m) => m.content).toSet(), {'Claude 的回答', 'GPT 的回答'});
    });
  });

  _flowTest('一个失败另一个成功：失败的给人话、标成没成功，另一个照常；失败的可以单独重试', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      await controller.setComparePartner(_gpt);
      gptStatus = 400;

      await send(controller, convo, '帮我写一封请假邮件');
      var all = await replies(convo.id);
      expect(all, hasLength(2));
      final claude = all.firstWhere((m) => m.modelId == 'claude-opus-5-5');
      final failed = all.firstWhere((m) => m.modelId == 'gpt-6.1-sol');
      expect(claude.content, 'Claude 的回答');
      expect(failed.isStreaming, isFalse);
      expect(failed.content, isNotEmpty, reason: '失败的那个里面是错误说明');
      expect(failed.content, isNot(contains('GPT 的回答')));
      expect(
        await chatService.loadFailedRevisionIds(convo.id, [
          claude.id,
          failed.id,
        ]),
        {failed.id},
      );
      // 有一个答出来了：标题照样起一次
      await waitFor(() => titles.isNotEmpty, '起标题');
      expect(titles, hasLength(1));

      // 切到失败的那个标签，点“重新生成”：单独重试它，用它自己的模型（GPT），
      // Claude 的回答不动、不再发一次
      await showVersion(controller, failed);
      gptStatus = 200;
      answers.clear();
      await controller.regenerateAtMessage(failed);
      await waitFor(() => idle(controller, convo.id), '重试结束');
      expect(answers, hasLength(1));
      expect(answers.single.claude, isFalse);
      all = await replies(convo.id);
      expect(all, hasLength(3));
      final retried = all.last;
      expect(retried.modelId, 'gpt-6.1-sol');
      expect(retried.content, 'GPT 的回答');
      expect(retried.groupId ?? retried.id, claude.groupId ?? claude.id);
      // 还是一个模型一个标签，不会变成三个
      final tabs = AipCompare.tabsFor(all, selectedVersion: retried.version);
      expect(tabs, hasLength(2));
      expect(tabs.last.message.id, retried.id);
      expect(tabs.last.count, 2);
    });
  });

  _flowTest('一个失败、另一个还在写的时候重试失败的那个：不打断正在写的', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      await controller.setComparePartner(_gpt);
      gptStatus = 400;
      claudeGate = Completer<void>();

      await controller.sendMessage(ChatInputData(text: '帮我写一封请假邮件'));
      final vm = controller.debugViewModel;
      await waitFor(
        () => answers.length == 2 && vm.streamingMessageIds.length == 1,
        'GPT 失败、Claude 还在写',
      );
      final failed = (await replies(
        convo.id,
      )).firstWhere((m) => m.modelId == 'gpt-6.1-sol');
      // 切到失败的那个标签（Claude 那一路此时没显示出来，照样在写）
      await showVersion(controller, failed);
      expect(vm.streamingMessageIds, hasLength(1));
      gptStatus = 200;
      gptGate = Completer<void>();
      answers.clear();
      await controller.regenerateAtMessage(failed);
      await waitFor(() => answers.length == 1, '重试的请求发出去');
      expect(answers.single.claude, isFalse);
      // Claude 那一路没被打断：两路都在写
      expect(vm.streamingMessageIds, hasLength(2));

      claudeGate!.complete();
      gptGate!.complete();
      await waitFor(() => idle(controller, convo.id), '两路都结束');
      final all = await replies(convo.id);
      expect(
        all.firstWhere((m) => m.modelId == 'claude-opus-5-5').content,
        'Claude 的回答',
        reason: 'Claude 的回答完整，没有被重试打断',
      );
      expect(all.last.modelId, 'gpt-6.1-sol');
      expect(all.last.content, 'GPT 的回答');
    });
  });

  _flowTest('停止：两个都停，已经写出来的各自留下', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      await controller.setComparePartner(_gpt);
      claudeGate = Completer<void>();
      gptGate = Completer<void>();

      await controller.sendMessage(ChatInputData(text: '帮我写一封请假邮件'));
      final vm = controller.debugViewModel;
      await waitFor(
        () => answers.length == 2 && vm.streamingMessageIds.length == 2,
        '两路都在写',
      );
      // 等两边的前半句都到了
      await Future<void>.delayed(const Duration(milliseconds: 400));

      await vm.cancelStreaming();
      expect(vm.streamingMessageIds, isEmpty);
      expect(
        controller.chatController.isConversationLoading(convo.id),
        isFalse,
      );
      final all = await replies(convo.id);
      expect(all, hasLength(2));
      for (final m in all) {
        expect(m.isStreaming, isFalse);
        expect(m.content.length, lessThan('Claude 的回答'.length));
      }
      expect(
        all.firstWhere((m) => m.modelId == 'claude-opus-5-5').content,
        'Claude 的回答'.substring(0, 'Claude 的回答'.length ~/ 2),
      );
      expect(
        all.firstWhere((m) => m.modelId == 'gpt-6.1-sol').content,
        'GPT 的回答'.substring(0, 'GPT 的回答'.length ~/ 2),
      );
      // 停掉之后假网关再把后半句发过来也不会写进去
      claudeGate!.complete();
      gptGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        (await replies(convo.id)).map((m) => m.content),
        all.map((m) => m.content),
      );
      expect(titles, isEmpty, reason: '两个都被停掉，没有成功的回答');
    });
  });

  _flowTest('开关只对当前对话生效：别的对话、新对话照常只问一个；点 ✕ 关掉后也只问一个', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final first = await open(controller);
      await controller.setComparePartner(_gpt);
      expect(AipCompare.partnerOf(chatService.getConversation(first.id)), _gpt);

      // 另开一个对话
      final second = await open(controller);
      expect(controller.comparePartner, isNull);
      await send(controller, second, '这个对话只问一个');
      expect(answers, hasLength(1));
      expect(answers.single.claude, isTrue);
      expect(await replies(second.id), hasLength(1));
      expect(
        AipCompare.wasUsed(chatService.getConversation(second.id)),
        isFalse,
      );

      // 回到第一个对话：还开着
      await controller.chatController.setCurrentConversationAndLoad(
        chatService.getConversation(first.id),
      );
      expect(controller.comparePartner, _gpt);
      answers.clear();
      await send(controller, first, '这个对话问两个');
      expect(answers, hasLength(2));

      // 一键关掉
      await controller.setComparePartner(null);
      expect(controller.comparePartner, isNull);
      expect(
        AipCompare.partnerOf(chatService.getConversation(first.id)),
        isNull,
      );
      answers.clear();
      await send(controller, first, '关掉之后');
      expect(answers, hasLength(1));
      expect(answers.single.claude, isTrue);
      // 已经有的对比回答不受影响
      expect(await replies(first.id), hasLength(3));
    });
  });

  _flowTest('单句入口一：长按发送键“这一句同时问 …”只管这一句，不打开常驻的对比', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      controller.debugViewModel.armCompareOnce(_gpt);
      await send(controller, convo, '这一句问两个');
      expect(answers, hasLength(2));
      expect(await replies(convo.id), hasLength(2));
      expect(controller.comparePartner, isNull, reason: '没有打开常驻的对比');

      answers.clear();
      await send(controller, convo, '下一句只问一个');
      expect(answers, hasLength(1));
      expect(answers.single.claude, isTrue);
      expect(await replies(convo.id), hasLength(3));
    });
  });

  _flowTest('单句入口二：回答下方“对比”——让另一个模型也答这一句，后面的消息还在', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      claudeText = '第一句的回答';
      await send(controller, convo, '第一句');
      claudeText = '第二句的回答';
      await send(controller, convo, '第二句');
      expect(answers, hasLength(2));
      expect(answers.every((a) => a.claude), isTrue);

      final firstAnswer = (await replies(convo.id)).first;
      answers.clear();
      gptText = 'GPT 对第一句的回答';
      final ok = await controller.debugViewModel.compareAtMessage(
        firstAnswer,
        _gpt,
      );
      expect(ok, isTrue);
      await waitFor(() => idle(controller, convo.id), '对比的回答结束');

      // 只多发了一次，发给 GPT，问的是第一句（不带后面的内容）
      expect(answers, hasLength(1));
      expect(answers.single.claude, isFalse);
      final text = sent(answers.single.body);
      expect(text, contains('第一句'));
      expect(text, isNot(contains('第二句')));
      expect(text, isNot(contains('第一句的回答')), reason: '让它自己答，不看另一个的回答');

      final all = await replies(convo.id);
      expect(all, hasLength(3), reason: '后面的消息保留');
      final added = all.firstWhere((m) => m.modelId == 'gpt-6.1-sol');
      expect(added.content, 'GPT 对第一句的回答');
      expect(added.groupId ?? added.id, firstAnswer.groupId ?? firstAnswer.id);
      expect(added.version, 1);
      expect(all.any((m) => m.content == '第二句的回答'), isTrue);
      expect(controller.comparePartner, isNull);
      expect(AipCompare.wasUsed(chatService.getConversation(convo.id)), isTrue);
    });
  });

  _flowTest('第二个模型和主模型一样、或者那一家已经不可用：只发一个', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      await controller.setComparePartner(_claude);
      await send(controller, convo, '两个都是同一个模型');
      expect(answers, hasLength(1));

      await controller.setComparePartner((
        providerKey: AipConfig.gptProviderKey,
        modelId: '已经下线的模型',
      ));
      answers.clear();
      await send(controller, convo, '第二个模型不在清单里');
      expect(answers, hasLength(1));
      expect(await replies(convo.id), hasLength(2));
    });
  });

  // 0.2.4 问题 6：对比回答里两个回答都能各自删，先删哪个都行；两个都删了回到正常状态。
  Future<void> deleteVersion(
    HomePageController controller,
    ChatMessage message,
  ) async {
    final gid = message.groupId ?? message.id;
    final versions = await chatService.loadMessageVersionHeaders(
      message.conversationId,
      {gid},
    );
    final removed = await controller.debugViewModel.deleteMessageVersions(
      message: message,
      versionsBefore: versions,
      deletedMessageIds: {message.id},
    );
    expect(removed, contains(message.id), reason: '删 ${message.modelId}');
  }

  for (final firstModel in ['claude-opus-5-5', 'gpt-6.1-sol']) {
    _flowTest('对比回答：先删 $firstModel 的，另一个马上能删；两个都删了只剩提问', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        final convo = await open(controller);
        await controller.setComparePartner(_gpt);
        await send(controller, convo, '删除测试');
        final all = await replies(convo.id);
        expect(all, hasLength(2));
        final group = all.first.groupId ?? all.first.id;
        final first = all.firstWhere((m) => m.modelId == firstModel);
        final second = all.firstWhere((m) => m.modelId != firstModel);

        await deleteVersion(controller, first);
        // 剩下的那个成了这个位置上唯一、而且是选中的回答
        final shown = controller.chatController.collapsedMessages;
        expect(shown.map((m) => m.role), ['user', 'assistant']);
        expect(shown.last.id, second.id);
        final left = controller.chatController.groupedMessages[group]!;
        expect(left.map((m) => m.id), [second.id]);
        // 只剩一个模型：不再按对比画（没有标签），剩下的就是普通的、带完整菜单的回答
        expect(AipCompare.tabsFor(left, selectedVersion: second.version), isEmpty);

        await deleteVersion(controller, second);
        final after = controller.chatController.collapsedMessages;
        expect(after.map((m) => m.role), ['user']);
        expect(await replies(convo.id), isEmpty);
        // 还能接着聊
        await send(controller, convo, '删完再问一句');
        expect(
          controller.chatController.collapsedMessages.last.role,
          'assistant',
        );
      });
    });
  }

  // 审查 2：两路都在写时删掉 GPT 那一路，只停 GPT，Claude 照常写完并落库；
  // 反过来 Claude（主路）在 GPT 还在写时不能单独删（界面上会提示），什么都不动。
  _flowTest('两路都在写：删 GPT 那一路只停它，Claude 照常写完；Claude 那一路要等写完才能删', (tester) async {
    final controller = await pumpHarness(tester);
    await tester.runAsync(() async {
      final convo = await open(controller);
      await controller.setComparePartner(_gpt);
      claudeGate = Completer<void>();
      gptGate = Completer<void>();
      await controller.sendMessage(ChatInputData(text: '两路都在写的时候删'));
      final vm = controller.debugViewModel;
      await waitFor(
        () => answers.length == 2 && vm.streamingMessageIds.length == 2,
        '两路都在写',
      );
      final all = await replies(convo.id);
      final claude = all.firstWhere((m) => m.modelId == 'claude-opus-5-5');
      final gpt = all.firstWhere((m) => m.modelId == 'gpt-6.1-sol');

      // Claude 是主路：GPT 还在写时不能单独删
      expect(vm.deleteBlockedByOtherLane(claude), isTrue);
      final gid = claude.groupId ?? claude.id;
      final blocked = await vm.deleteMessageVersions(
        message: claude,
        versionsBefore: await chatService.loadMessageVersionHeaders(
          convo.id,
          {gid},
        ),
        deletedMessageIds: {claude.id},
      );
      expect(blocked, isEmpty);
      expect(vm.streamingMessageIds, hasLength(2), reason: '两路都没被停');

      // 删 GPT（还在写）：只停它
      expect(vm.deleteBlockedByOtherLane(gpt), isFalse);
      await deleteVersion(controller, gpt);
      expect(vm.streamingMessageIds, {claude.id}, reason: 'Claude 那一路还在写');
      expect(controller.chatController.isConversationLoading(convo.id), isTrue);

      claudeGate!.complete();
      await waitFor(() => idle(controller, convo.id), 'Claude 写完');
      final left = await replies(convo.id);
      expect(left.map((m) => m.modelId), ['claude-opus-5-5']);
      expect(left.single.content, 'Claude 的回答', reason: 'Claude 的回答完整');
      expect(left.single.isStreaming, isFalse);
      // 现在 Claude 也能删了
      expect(vm.deleteBlockedByOtherLane(left.single), isFalse);
      await deleteVersion(controller, left.single);
      expect(await replies(convo.id), isEmpty);
    });
  });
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
