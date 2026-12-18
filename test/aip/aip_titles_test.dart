// 对话标题（0.1.9）：
//   1. 新对话第一轮回复时标题还没起，通知上不显示“新对话”，用用户第一条消息的开头；
//      标题起好后，还留在通知栏里的完成通知换成新标题。
//   2. 自动起标题在我们的固定服务商下确实会发请求、会把标题改掉；
//      失败或回了空内容时用第一条消息的开头，不让对话一直叫“新对话”。
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/aip/aip_background.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/aip_titles.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/mcp_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/mcp/mcp_tool_service.dart';
import 'package:Kelivo/core/services/mobile_background.dart';
import 'package:Kelivo/features/home/controllers/chat_actions.dart';
import 'package:Kelivo/features/home/controllers/home_page_controller.dart';
import 'package:Kelivo/features/home/controllers/scroll_controller.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';
  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('规则', () {
    test('取消息开头当标题：压成一行、最多 18 个字、截断加省略号', () {
      expect(AipTitles.snippet('周报怎么写'), '周报怎么写');
      expect(AipTitles.snippet('  帮我看看\n这段代码\t有什么问题  '), '帮我看看 这段代码 有什么问题');
      final long = AipTitles.snippet('请帮我写一篇两千字的文章，主题是人工智能对教育行业的长期影响');
      expect(long, '请帮我写一篇两千字的文章，主题是人工…');
      expect(long.runes.length, 19);
      // 开头的 Markdown 记号不要
      expect(AipTitles.snippet('# 会议纪要\n今天讨论了'), '会议纪要 今天讨论了');
      expect(AipTitles.snippet('> 引用一段话'), '引用一段话');
      // 表情等占两个码元的字符不会被截成半个
      expect(AipTitles.snippet('😀' * 30).runes.length, 19);
      expect(AipTitles.snippet('   '), '');
    });

    test('通知标题：有名字用名字；还叫“新对话”用第一条消息的开头', () {
      expect(AipTitles.isPlaceholder('新对话', '新对话'), isTrue);
      expect(AipTitles.isPlaceholder('', '新对话'), isTrue);
      expect(AipTitles.isPlaceholder(null, '新对话'), isTrue);
      expect(AipTitles.isPlaceholder('周报怎么写', '新对话'), isFalse);
      expect(
        AipTitles.forNotification(
          title: '新对话',
          defaultTitle: '新对话',
          firstUserText: '帮我把这段话翻译成英文',
        ),
        '帮我把这段话翻译成英文',
      );
      expect(
        AipTitles.forNotification(
          title: '翻译练习',
          defaultTitle: '新对话',
          firstUserText: '帮我把这段话翻译成英文',
        ),
        '翻译练习',
      );
      // 只发了图片、没有文字：返回空，由通知那边换成“AI Pilot 对话”
      expect(
        AipTitles.forNotification(
          title: '新对话',
          defaultTitle: '新对话',
          firstUserText: null,
        ),
        '',
      );
    });
  });

  group('什么时候起标题', () {
    bool should({
      required bool newRound,
      String? title = '新对话',
      bool scheduled = false,
      String? defaultTitle = '新对话',
    }) => AipTitles.shouldGenerateAfterReply(
      newMessageRound: newRound,
      scheduled: scheduled,
      title: title,
      defaultTitle: defaultTitle,
    );

    test('发新消息的那一轮照常起；“重新生成”只在对话还没名字时起', () {
      expect(should(newRound: true), isTrue);
      expect(
        should(newRound: true, title: '周报'),
        isTrue,
        reason: '已有名字时由起标题那一步自己跳过',
      );
      // 第一轮失败后点“重新生成”成功：对话还叫“新对话” → 起
      expect(should(newRound: false), isTrue);
      expect(should(newRound: false, title: ''), isTrue);
      // 已经有名字的对话，重新生成不改名
      expect(should(newRound: false, title: '周报'), isFalse);
      // 定时任务、拿不到默认名时：按上游的来
      expect(should(newRound: false, scheduled: true), isFalse);
      expect(should(newRound: false, defaultTitle: null), isFalse);
    });
  });

  group('通知（协调器）', () {
    const channel = MethodChannel('test.aip_titles');
    final calls = <MethodCall>[];
    late MobileBackgroundCoordinator coordinator;
    var title = '';

    setUp(() async {
      calls.clear();
      title = '';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return call.method == 'sync' || call.method == 'getStatus'
                ? <String, dynamic>{'notificationsAuthorized': true}
                : null;
          });
      coordinator = MobileBackgroundCoordinator(
        channel: channel,
        platform: TargetPlatform.android,
      )..titleResolver = (_) => title;
      await coordinator.configure(
        AipBackground.defaults,
        await AppLocalizations.delegate.load(const Locale('zh')),
      );
    });

    tearDown(() {
      coordinator.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    Map<dynamic, dynamic> lastSync() =>
        calls.lastWhere((c) => c.method == 'sync').arguments as Map;

    test('标题现取：第一轮用消息开头，标题起好后完成通知用新标题', () async {
      title = '帮我写一份周报';
      await coordinator.start(
        id: 'a',
        conversationId: 'c-a',
        title: '新对话',
        cancel: () async {},
      );
      await coordinator.flush();
      expect((lastSync()['tasks'] as List).single['title'], '帮我写一份周报');

      // 生成途中对话有了名字（比如用户自己改了名）：常驻通知跟着变
      title = '周报';
      coordinator.update('a', phase: BackgroundTaskPhase.generating);
      await coordinator.flush();
      expect((lastSync()['tasks'] as List).single['title'], '周报');

      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('a', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      final shown = calls.singleWhere((c) => c.method == 'showCompletion');
      expect((shown.arguments as Map)['title'], '周报');
      expect((shown.arguments as Map)['publicTitle'], 'AI Pilot 对话');
    });

    test('既没有名字也没有文字（只发了图）：用“AI Pilot 对话”', () async {
      title = '';
      await coordinator.start(
        id: 'a',
        conversationId: 'c-a',
        title: '',
        cancel: () async {},
      );
      await coordinator.flush();
      expect((lastSync()['tasks'] as List).single['title'], 'AI Pilot 对话');
    });

    test('标题起好后：通知原生侧把还留着的完成通知换成新标题', () async {
      await coordinator.updateCompletionTitle('c-a', ' 周报写法 ');
      await coordinator.flush();
      final update = calls.singleWhere((c) => c.method == 'updateCompletion');
      expect(update.arguments, {'conversationId': 'c-a', 'title': '周报写法'});
      // 空标题不发
      calls.clear();
      await coordinator.updateCompletionTitle('c-a', '  ');
      await coordinator.flush();
      expect(calls.where((c) => c.method == 'updateCompletion'), isEmpty);
    });
  });

  group('自动起标题（固定服务商）', () {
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
    final titleRequests = <({String path, Map<String, dynamic> body})>[];
    final titleErrors = <Object>[];
    // 假网关对“起标题”请求的回答：状态码 + 标题文字
    var titleStatus = 200;
    var titleText = '周报写法';

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('aip_title_');
      previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(directory.path);
      repository = ChatDatabaseRepository.open(
        file: File('${directory.path}/kelivo.db'),
      );
      await repository.ensureReady();
      chatService = ChatService(existingRepository: repository);
      await chatService.init();
      titleRequests.clear();
      titleErrors.clear();
      titleStatus = 200;
      titleText = '周报写法';
      gw = FakeGateway();
      fake = gw.client();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decodeStream(req);
        final res = req.response;
        final path = req.uri.path;
        if (path == '/v1/messages' || path == '/v1/chat/completions') {
          titleRequests.add((
            path: path,
            body: jsonDecode(body) as Map<String, dynamic>,
          ));
          res.statusCode = titleStatus;
          res.headers.contentType = ContentType.json;
          res.add(
            utf8.encode(
              jsonEncode(
                titleStatus != 200
                    ? {
                        'error': {'type': 'api_error', 'message': 'boom'},
                      }
                    : path == '/v1/messages'
                    ? {
                        'id': 'msg_t',
                        'type': 'message',
                        'role': 'assistant',
                        'model': 'claude-opus-5-5',
                        'content': [
                          {'type': 'text', 'text': titleText},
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
                            'message': {
                              'role': 'assistant',
                              'content': titleText,
                            },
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
      previousOverrides = HttpOverrides.current;
      HttpOverrides.global = AipHttpOverrides();
      AipNetworkGuard.debugGatewayConnector = (url) =>
          Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
    });

    tearDown(() async {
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
      controller!.debugViewModel.onBackgroundTaskError = (task, error) {
        titleErrors.add(error);
      };
      addTearDown(settings.dispose);
      addTearDown(assistantProvider.dispose);
      return controller!;
    }

    Future<String> seed({String? provider, String? model}) async {
      final convo = await chatService.createConversation(
        title: '新对话',
        assistantId: assistantProvider.currentAssistantId,
      );
      await chatService.addMessage(
        conversationId: convo.id,
        role: 'user',
        content: '帮我写一份这周的工作周报，\n要分三个部分',
      );
      await chatService.addMessage(
        conversationId: convo.id,
        role: 'assistant',
        content: '好的，这是周报的草稿……',
      );
      return convo.id;
    }

    testWidgets('默认设置下起标题是开着的，用当前对话的模型，请求发往固定网关，标题被改掉', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        expect(settings.isTitleGenerationEnabled, isTrue);
        expect(
          settings.titleModelProvider,
          isNull,
          reason: '没有单独的标题模型：跟随对话的模型',
        );
        final id = await seed();
        // 第一轮回复期间：对话还叫“新对话”，通知标题用消息开头
        expect(
          ChatActions.debugCurrent!.notificationTitleFor(id),
          '帮我写一份这周的工作周报， 要分三个…',
        );

        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);

        expect(titleRequests, hasLength(1));
        final req = titleRequests.single;
        expect(req.path, '/v1/messages');
        expect(req.body['model'], 'claude-opus-5-5');
        expect(req.body['stream'], isNot(true));
        expect(req.body.containsKey('tools'), isFalse);
        expect(jsonEncode(req.body['messages']), contains('工作周报'));
        expect(chatService.getConversation(id)!.title, '周报写法');
        expect(titleErrors, isEmpty);
        // 起好之后通知标题用它
        expect(ChatActions.debugCurrent!.notificationTitleFor(id), '周报写法');
        // 只连过我们的网关
        expect(AipNetworkGuard.blockedHosts, isEmpty);
      });
    });

    testWidgets('起标题的请求失败：用第一条消息的开头当标题，不弹报错', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        titleStatus = 500;
        final id = await seed();
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        expect(titleRequests, isNotEmpty, reason: '请求确实发了');
        expect(chatService.getConversation(id)!.title, '帮我写一份这周的工作周报， 要分三个…');
        expect(titleErrors, isEmpty);
      });
    });

    testWidgets('模型回了空标题：同样用第一条消息的开头', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        titleText = '   ';
        final id = await seed();
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        expect(chatService.getConversation(id)!.title, '帮我写一份这周的工作周报， 要分三个…');
        expect(titleErrors, isEmpty);
      });
    });

    testWidgets('兜底的标题是临时的：下一轮成功时模型再起一次，起成后定下来', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        const fallback = '帮我写一份这周的工作周报， 要分三个…';
        titleStatus = 500;
        final id = await seed();
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        expect(chatService.getConversation(id)!.title, fallback);
        expect(
          settings.aipProvisionalTitles.isProvisional(id, fallback),
          isTrue,
        );
        // 通知标题照常用这个临时标题
        expect(ChatActions.debugCurrent!.notificationTitleFor(id), fallback);

        // 下一轮回复成功后再起：这次网关正常
        titleRequests.clear();
        titleStatus = 200;
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        expect(titleRequests, hasLength(1));
        expect(chatService.getConversation(id)!.title, '周报写法');
        expect(settings.aipProvisionalTitles.contains(id), isFalse);

        // 定下来之后不再起
        titleRequests.clear();
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        expect(titleRequests, isEmpty);
        expect(titleErrors, isEmpty);
      });
    });

    testWidgets('一直起不成：再试 3 次后不再试，标题就定成消息开头', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        const fallback = '帮我写一份这周的工作周报， 要分三个…';
        titleStatus = 500;
        final id = await seed();
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        var rounds = 0;
        for (var i = 0; i < 6; i++) {
          titleRequests.clear();
          await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
          if (titleRequests.isNotEmpty) rounds++;
        }
        expect(rounds, 3, reason: '之后的几轮不再发起标题的请求');
        expect(chatService.getConversation(id)!.title, fallback);
        expect(settings.aipProvisionalTitles.contains(id), isFalse);
        expect(titleErrors, isEmpty);
      });
    });

    testWidgets('临时标题被用户自己改了名：不再动它', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        titleStatus = 500;
        final id = await seed();
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        expect(settings.aipProvisionalTitles.contains(id), isTrue);
        await chatService.renameConversation(id, '我的周报');
        titleRequests.clear();
        titleStatus = 200;
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        expect(titleRequests, isEmpty);
        expect(chatService.getConversation(id)!.title, '我的周报');
        expect(settings.aipProvisionalTitles.contains(id), isFalse);
      });
    });

    testWidgets('手动要求给有名字的对话重新起标题、失败了：照实报错，名字不变', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        final id = await seed();
        await chatService.renameConversation(id, '我的周报');
        titleStatus = 500;
        await controller.debugViewModel.debugMaybeGenerateTitleFor(
          id,
          force: true,
        );
        expect(titleRequests, isNotEmpty);
        expect(chatService.getConversation(id)!.title, '我的周报');
        expect(titleErrors, hasLength(1));
        expect(settings.aipProvisionalTitles.contains(id), isFalse);
      });
    });

    testWidgets('已经有名字的对话不重复起、不被兜底覆盖', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        final id = await seed();
        await chatService.renameConversation(id, '我自己起的名字');
        titleStatus = 500;
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        expect(titleRequests, isEmpty);
        expect(chatService.getConversation(id)!.title, '我自己起的名字');
      });
    });

    testWidgets('GPT 的对话：起标题走 /v1/chat/completions', (tester) async {
      final controller = await pumpHarness(tester);
      await tester.runAsync(() async {
        await settings.setCurrentModel('GPT', 'gpt-6.1-sol');
        final id = await seed();
        await controller.debugViewModel.debugMaybeGenerateTitleFor(id);
        expect(titleRequests.single.path, '/v1/chat/completions');
        expect(titleRequests.single.body['model'], 'gpt-6.1-sol');
        expect(chatService.getConversation(id)!.title, '周报写法');
      });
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
