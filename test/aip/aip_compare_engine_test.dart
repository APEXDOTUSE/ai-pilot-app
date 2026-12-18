// “同时问两个模型”的引擎部分：
//   - 一个对话里并行的两路各算各的（ActiveStreamingMessageStore）；
//   - 一路失败不影响另一路；停止 = 两路都停；
//   - 起标题 / 摘要 / 建议问题一个对话一轮只做一次（等最后一路结束）；
//   - 常驻通知按对话计（不会说成“2 个对话正在回复”）、完成通知一个对话只发一条。
import 'dart:async';

import 'package:Kelivo/aip/aip_background.dart';
import 'package:Kelivo/aip/aip_stall.dart';
import 'package:Kelivo/core/database/generation_run.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/mobile_background.dart';
import 'package:Kelivo/features/home/controllers/active_streaming_message_store.dart';
import 'package:Kelivo/features/home/controllers/chat_actions.dart';
import 'package:Kelivo/features/home/controllers/chat_controller.dart';
import 'package:Kelivo/features/home/controllers/generation_controller.dart';
import 'package:Kelivo/features/home/controllers/home_view_model.dart';
import 'package:Kelivo/features/home/controllers/stream_controller.dart';
import 'package:Kelivo/features/home/services/message_builder_service.dart';
import 'package:Kelivo/features/home/services/message_generation_service.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/business_test_harness.dart';

const _cid = 'conversation-1';

/// 不落库的 ChatService：只记下每一路最后是以什么状态结束的。
class _RecordingChatService extends ChatService {
  final terminal = <String, GenerationRunState>{};
  final saved = <String, ChatMessage>{};

  @override
  Future<GenerationRun?> finalizeGenerationRunSilent({
    required ChatMessage message,
    required List<Map<String, dynamic>> toolEvents,
    required String? generationRunId,
    required GenerationRunState? expectedState,
    required int? expectedStateRevision,
    required GenerationRunState terminalState,
    int? checkpointSeq,
    String? errorCode,
  }) async {
    terminal[message.id] = terminalState;
    saved[message.id] = message;
    return null;
  }
}

class _Harness {
  _Harness(this.actions, this.service, this.settings);
  final ChatActions actions;
  final _RecordingChatService service;
  final SettingsProvider settings;

  var titles = 0;
  var summaries = 0;
  var suggestions = 0;
  final loading = <bool>[];
  final errors = <String>[];
  var laneChanges = 0;

  bool get isLoading => actions.chatController.isConversationLoading(_cid);

  /// 引擎里的收尾要等界面那边的定时器（打字机缓冲等）走完；测试里时间是假的，
  /// 所以一边推时间一边等，最多等 5 秒（假的）。
  Future<void> drive(WidgetTester tester, Future<void> work) async {
    var done = false;
    Object? error;
    unawaited(
      work.then<void>(
        (_) => done = true,
        onError: (Object e) {
          error = e;
          done = true;
        },
      ),
    );
    for (var i = 0; i < 100 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(done, isTrue, reason: '引擎的收尾 5 秒内没做完');
    if (error != null) throw error!;
  }

  Future<void> finish(WidgetTester tester, StreamingState state) =>
      drive(tester, actions.debugFinishStreaming(state));

  Future<void> fail(WidgetTester tester, Object error, StreamingState state) =>
      drive(tester, actions.debugHandleStreamError(error, state));

  Future<void> stop(WidgetTester tester) =>
      drive(tester, actions.cancelStreamingById(_cid, userRequested: true));

  StreamingState lane(String id, {required String model}) => StreamingState(
    GenerationContext(
      assistantMessage: ChatMessage(
        id: id,
        role: 'assistant',
        conversationId: _cid,
        groupId: 'answer',
        version: id == 'claude' ? 0 : 1,
        providerId: model.startsWith('claude') ? 'Claude' : 'GPT',
        modelId: model,
        isStreaming: true,
      ),
      apiMessages: const [],
      userImagePaths: const [],
      allowImagesApiRouting: false,
      providerKey: model.startsWith('claude') ? 'Claude' : 'GPT',
      modelId: model,
      assistant: null,
      settings: settings,
      config: ProviderConfig(
        id: 'test',
        enabled: true,
        name: 'test',
        apiKey: '',
        baseUrl: '',
      ),
      toolDefs: const [],
      supportsReasoning: false,
      enableReasoning: false,
      streamOutput: true,
      // 发新消息的那一轮：两路都带着“结束后起标题”
      generateTitleOnFinish: true,
    ),
  )..requestStartedAt = DateTime.now();

  /// 模拟“同时问两个模型”刚发出去：主路（Claude）+ 并行路（GPT），对话进入生成中。
  ({StreamingState claude, StreamingState gpt}) startBoth() {
    final claude = lane('claude', model: 'claude-opus-5-5');
    final gpt = lane('gpt', model: 'gpt-6.1-sol');
    actions.debugTrackActiveMessage(claude.ctx.assistantMessage, state: claude);
    actions.debugTrackParallelMessage(gpt.ctx.assistantMessage, state: gpt);
    actions.streamController.markStreamingStarted(claude.messageId);
    actions.streamController.markStreamingStarted(gpt.messageId);
    actions.chatController.setConversationLoading(_cid, true);
    return (claude: claude, gpt: gpt);
  }
}

Future<_Harness> _pump(WidgetTester tester) async {
  final service = _RecordingChatService();
  final settings = SettingsProvider(createBusinessTestPreferences());
  final background = MobileBackgroundCoordinator(
    platform: TargetPlatform.linux,
  );
  addTearDown(settings.dispose);
  addTearDown(background.dispose);
  late ChatActions actions;
  await tester.pumpWidget(
    ChangeNotifierProvider<SettingsProvider>.value(
      value: settings,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) {
            final chatController = ChatController(chatService: service);
            final streamController = StreamController(
              onStateChanged: () {},
              getSettingsProvider: () => settings,
              getCurrentConversationId: () => _cid,
            );
            final messageBuilder = MessageBuilderService(
              chatService: service,
              contextProvider: context,
            );
            final generationController = GenerationController(
              chatService: service,
              chatController: chatController,
              streamController: streamController,
              messageBuilderService: messageBuilder,
              contextProvider: context,
              onStateChanged: () {},
              getTitleForLocale: (_) => 'title',
            );
            final messageGeneration = MessageGenerationService(
              chatService: service,
              messageBuilderService: messageBuilder,
              generationController: generationController,
              streamController: streamController,
              contextProvider: context,
            );
            final viewModel = HomeViewModel(
              chatService: service,
              messageBuilderService: messageBuilder,
              messageGenerationService: messageGeneration,
              generationController: generationController,
              streamController: streamController,
              chatController: chatController,
              contextProvider: context,
              getTitleForLocale: (_) => 'title',
            );
            actions = ChatActions(
              chatService: service,
              chatController: chatController,
              streamController: streamController,
              generationController: generationController,
              messageGenerationService: messageGeneration,
              contextProvider: context,
              viewModel: viewModel,
              backgroundCoordinator: background,
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    ),
  );
  addTearDown(actions.streamController.dispose);
  final harness = _Harness(actions, service, settings);
  actions.onMaybeGenerateTitle = (_) => harness.titles++;
  actions.onMaybeGenerateSummary = (_) => harness.summaries++;
  actions.onMaybeGenerateSuggestions = (_) => harness.suggestions++;
  actions.onLoadingChanged = (_, value) => harness.loading.add(value);
  actions.onStreamError = harness.errors.add;
  actions.onParallelLaneChanged = (_) => harness.laneChanges++;
  return harness;
}

/// 引擎用例：结束前把时间往后推一截，让“对话不再生成后 10 秒放开屏幕常亮”的定时器走完
/// （否则测试框架会报还有定时器没结束）。
void _engineTest(
  String description,
  Future<void> Function(WidgetTester tester) body,
) => testWidgets(description, (tester) async {
  await body(tester);
  await tester.pump(const Duration(seconds: 11));
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues(const {});

  group('并行路的登记', () {
    ChatMessage message(String id, {String conversation = 'c'}) => ChatMessage(
      id: id,
      role: 'assistant',
      content: '',
      conversationId: conversation,
      isStreaming: true,
    );

    test('多一路不覆盖原来那一路，两路都算在跑；各自结束各自摘掉', () {
      final store = ActiveStreamingMessageStore();
      final first = message('first');
      final second = message('second');
      store.put(first);
      store.addParallel(second);
      expect(store['c']!.id, 'first', reason: '主路还是原来那个');
      expect(store.isActive(first), isTrue);
      expect(store.isActive(second), isTrue);
      expect(store.isParallel(second), isTrue);
      expect(store.isParallel(first), isFalse);
      expect(store.messageIds, {'first', 'second'});
      expect(store.allOf('c').map((m) => m.id), ['first', 'second']);
      expect(store.hasOther('c', 'first'), isTrue);
      expect(store.hasOther('c', 'second'), isTrue);

      // 并行路写了点内容：更新的是它自己，不会抢主路的位置
      store.put(second.copyWith(content: '写了一半'));
      expect(store['c']!.id, 'first');
      expect(store.latest(second)!.content, '写了一半');

      store.removeIfMatches(first);
      expect(store['c'], isNull);
      expect(store.isActive(second), isTrue);
      expect(store.conversationIds, {'c'});
      expect(store.hasOther('c', 'second'), isFalse);
      expect(store.hasOther('c', 'first'), isTrue);

      store.removeIfMatches(second);
      expect(store.isNotEmpty, isFalse);
      expect(store.latest(second), isNull);
    });

    test('没有并行路时和以前一样：同一个对话后来的覆盖先来的', () {
      final store = ActiveStreamingMessageStore();
      final first = message('first');
      final second = message('second');
      store.put(first);
      store.put(second);
      expect(store.isActive(first), isFalse);
      expect(store.isActive(second), isTrue);
      expect(store.hasOther('c', 'second'), isFalse);
      expect(store.parallelOf('c'), isEmpty);
    });

    test('别的对话互不相干', () {
      final store = ActiveStreamingMessageStore();
      store.addParallel(message('a', conversation: 'c1'));
      store.put(message('b', conversation: 'c2'));
      expect(store.hasOther('c1', 'a'), isFalse);
      expect(store.hasOther('c2', 'b'), isFalse);
      expect(store.conversationIds, {'c1', 'c2'});
    });
  });

  group('两路一起答', () {
    _engineTest('两个都成功：第一个结束时对话还在生成、不起标题；第二个结束才起，一共只起一次', (tester) async {
      final h = await _pump(tester);
      final lanes = h.startBoth();
      await h.actions.debugHandleStreamChunk(
        const TextDelta(id: 't', text: 'GPT 的回答'),
        lanes.gpt,
      );
      await h.actions.debugHandleStreamChunk(
        const TextDelta(id: 't', text: 'Claude 的回答'),
        lanes.claude,
      );
      await tester.pump(const Duration(milliseconds: 200));

      // GPT 先写完
      await h.finish(tester, lanes.gpt);
      expect(h.service.terminal['gpt'], GenerationRunState.completed);
      expect(h.service.saved['gpt']!.content, 'GPT 的回答');
      expect(h.service.saved['gpt']!.modelId, 'gpt-6.1-sol');
      expect(h.isLoading, isTrue, reason: 'Claude 还在写');
      expect(h.loading, isNot(contains(false)));
      expect(h.titles, 0);
      expect(h.summaries, 0);
      expect(h.suggestions, 0);
      expect(h.actions.activeStreamingMessageIds, {'claude'});
      expect(h.laneChanges, greaterThan(0), reason: '界面被通知去刷新标签上的状态');

      await h.finish(tester, lanes.claude);
      expect(h.service.terminal['claude'], GenerationRunState.completed);
      expect(h.service.saved['claude']!.content, 'Claude 的回答');
      expect(h.service.saved['claude']!.modelId, 'claude-opus-5-5');
      expect(h.isLoading, isFalse);
      expect(h.titles, 1, reason: '一个对话只起一次标题');
      expect(h.summaries, 1);
      expect(h.suggestions, 1);
      expect(h.actions.activeStreamingMessageIds, isEmpty);
      expect(h.errors, isEmpty);
    });

    _engineTest('主路先写完也一样：等并行路结束才收尾', (tester) async {
      final h = await _pump(tester);
      final lanes = h.startBoth();
      await h.finish(tester, lanes.claude);
      expect(h.isLoading, isTrue);
      expect(h.titles, 0);
      expect(h.actions.activeStreamingMessageId(_cid), 'gpt');
      await h.finish(tester, lanes.gpt);
      expect(h.isLoading, isFalse);
      expect(h.titles, 1);
      expect(h.summaries, 1);
    });

    _engineTest('一个失败另一个成功：失败的落成“失败”并给出人话，另一个照常写完', (tester) async {
      final h = await _pump(tester);
      final lanes = h.startBoth();
      await h.actions.debugHandleStreamChunk(
        const TextDelta(id: 't', text: '写到一半'),
        lanes.claude,
      );
      // GPT 那边过载
      await h.fail(
        tester,
        const HttpExceptionLike(
          'HTTP 529: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}',
        ),
        lanes.gpt,
      );
      expect(h.service.terminal['gpt'], GenerationRunState.failed);
      expect(h.service.saved['gpt']!.content, contains('繁忙'));
      expect(
        h.service.saved['gpt']!.content,
        isNot(contains('Provider error')),
      );
      expect(h.errors, hasLength(1));
      // 另一路没受影响
      expect(h.service.terminal.containsKey('claude'), isFalse);
      expect(h.actions.activeStreamingMessageIds, {'claude'});
      expect(h.isLoading, isTrue);
      expect(lanes.claude.stopRequested, isFalse);
      expect(h.titles, 0);

      await h.actions.debugHandleStreamChunk(
        const TextDelta(id: 't', text: '，写完了'),
        lanes.claude,
      );
      await tester.pump(const Duration(milliseconds: 200));
      await h.finish(tester, lanes.claude);
      expect(h.service.terminal['claude'], GenerationRunState.completed);
      expect(h.service.saved['claude']!.content, '写到一半，写完了');
      expect(h.isLoading, isFalse);
      expect(h.titles, 1);
    });

    _engineTest('先成功一个、后一个失败：标题照样起一次（前面那个答出来了）', (tester) async {
      final h = await _pump(tester);
      final lanes = h.startBoth();
      await h.finish(tester, lanes.claude);
      expect(h.titles, 0);
      await h.fail(tester, StateError('boom'), lanes.gpt);
      expect(h.service.terminal['gpt'], GenerationRunState.failed);
      expect(h.isLoading, isFalse);
      expect(h.titles, 1);
      expect(h.summaries, 1);
      expect(h.suggestions, 1);
    });

    _engineTest('两个都失败：对话不再生成中，不起标题', (tester) async {
      final h = await _pump(tester);
      final lanes = h.startBoth();
      await h.fail(tester, StateError('a'), lanes.claude);
      expect(h.isLoading, isTrue);
      await h.fail(tester, StateError('b'), lanes.gpt);
      expect(h.isLoading, isFalse);
      expect(h.service.terminal, {
        'claude': GenerationRunState.failed,
        'gpt': GenerationRunState.failed,
      });
      expect(h.titles, 0);
      expect(h.errors, hasLength(2));
    });

    _engineTest('停止：两路都停，已经写出来的内容各自落库', (tester) async {
      final h = await _pump(tester);
      final lanes = h.startBoth();
      await h.actions.debugHandleStreamChunk(
        const TextDelta(id: 't', text: 'Claude 写了一半'),
        lanes.claude,
      );
      await h.actions.debugHandleStreamChunk(
        const TextDelta(id: 't', text: 'GPT 写了一半'),
        lanes.gpt,
      );
      await tester.pump(const Duration(milliseconds: 200));

      final stop = h.actions.cancelStreamingById(_cid, userRequested: true);
      // 一按下去两路就都标成“要停”，不等收尾
      expect(h.actions.isStopping(_cid), isTrue);
      await tester.pump();
      expect(lanes.claude.stopRequested, isTrue);
      expect(lanes.gpt.stopRequested, isTrue);
      await h.drive(tester, stop);

      expect(h.service.terminal, {
        'claude': GenerationRunState.cancelled,
        'gpt': GenerationRunState.cancelled,
      });
      expect(h.service.saved['claude']!.content, 'Claude 写了一半');
      expect(h.service.saved['gpt']!.content, 'GPT 写了一半');
      expect(h.service.saved['claude']!.isStreaming, isFalse);
      expect(h.service.saved['gpt']!.isStreaming, isFalse);
      expect(h.actions.activeStreamingMessageIds, isEmpty);
      expect(h.isLoading, isFalse);
      expect(h.actions.isStopping(_cid), isFalse);
      expect(h.titles, 0, reason: '两个都被停掉，没有成功的回答');
      // 停下之后再来的内容不会被写进去
      await h.actions.debugHandleStreamChunk(
        const TextDelta(id: 't', text: '迟到的'),
        lanes.gpt,
      );
      expect(lanes.gpt.fullContentRaw, 'GPT 写了一半');
    });

    _engineTest('一个已经写完、另一个被停掉：标题起一次', (tester) async {
      final h = await _pump(tester);
      final lanes = h.startBoth();
      await h.finish(tester, lanes.claude);
      expect(h.titles, 0);
      await h.stop(tester);
      expect(h.service.terminal, {
        'claude': GenerationRunState.completed,
        'gpt': GenerationRunState.cancelled,
      });
      expect(h.isLoading, isFalse);
      expect(h.titles, 1);
    });

    _engineTest('只有并行路在跑（主路早结束了）时停止也停得掉', (tester) async {
      final h = await _pump(tester);
      final lanes = h.startBoth();
      await h.fail(tester, StateError('a'), lanes.claude);
      expect(h.actions.activeStreamingMessageIds, {'gpt'});
      await h.stop(tester);
      expect(h.service.terminal['gpt'], GenerationRunState.cancelled);
      expect(h.actions.activeStreamingMessageIds, isEmpty);
      expect(h.isLoading, isFalse);
    });

    _engineTest('只问一个模型时和以前一样：结束就起标题、不再生成中', (tester) async {
      final h = await _pump(tester);
      final only = h.lane('claude', model: 'claude-opus-5-5');
      h.actions.debugTrackActiveMessage(only.ctx.assistantMessage, state: only);
      h.actions.chatController.setConversationLoading(_cid, true);
      await h.finish(tester, only);
      expect(h.titles, 1);
      expect(h.summaries, 1);
      expect(h.suggestions, 1);
      expect(h.isLoading, isFalse);
      expect(h.laneChanges, 0);
    });

    _engineTest('“单独重试这一个”的判断：同一条回答下还有别的路在写', (tester) async {
      final h = await _pump(tester);
      final lanes = h.startBoth();
      final failedGpt = lanes.gpt.ctx.assistantMessage;
      await h.fail(tester, StateError('boom'), lanes.gpt);
      // GPT 失败了、Claude 还在写：重试 GPT 不该打断 Claude
      expect(h.actions.hasOtherActiveGenerationInGroup(failedGpt), isTrue);
      // 别的回答位置不算
      expect(
        h.actions.hasOtherActiveGenerationInGroup(
          ChatMessage(
            id: 'older',
            role: 'assistant',
            content: '更早的一条回答',
            conversationId: _cid,
          ),
        ),
        isFalse,
      );
      await h.finish(tester, lanes.claude);
      expect(h.actions.hasOtherActiveGenerationInGroup(failedGpt), isFalse);
    });
  });

  group('通知（协调器）：按对话计', () {
    const channel = MethodChannel('test.aip_compare_bg');
    final calls = <MethodCall>[];
    late AppLocalizations l10n;

    setUp(() async {
      calls.clear();
      AipStall.debugHeartbeatDisabled = true;
      l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return call.method == 'sync' || call.method == 'getStatus'
                ? <String, dynamic>{'notificationsAuthorized': true}
                : null;
          });
    });

    tearDown(() {
      AipStall.debugHeartbeatDisabled = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    Future<MobileBackgroundCoordinator> make() async {
      final coordinator = MobileBackgroundCoordinator(
        channel: channel,
        platform: TargetPlatform.android,
      )..titleResolver = (id) => id == 'c-a' ? '请假邮件' : '另一个对话';
      addTearDown(coordinator.dispose);
      await coordinator.configure(AipBackground.defaults, l10n);
      return coordinator;
    }

    Map<dynamic, dynamic> lastSync() =>
        calls.lastWhere((c) => c.method == 'sync').arguments as Map;
    List<MethodCall> completions() =>
        calls.where((c) => c.method == 'showCompletion').toList();
    Future<void> start(
      MobileBackgroundCoordinator coordinator,
      String id,
      String conversation, {
      Future<void> Function()? cancel,
    }) => coordinator.start(
      id: id,
      conversationId: conversation,
      title: '新对话',
      cancel: cancel ?? () async {},
    );

    test('一个对话的两路：常驻通知是一条，写“两个模型正在回答”，不是“2 个对话正在回复”', () async {
      final coordinator = await make();
      await start(coordinator, 'run-claude', 'c-a');
      await start(coordinator, 'run-gpt', 'c-a');
      await coordinator.flush();
      final snap = lastSync();
      final tasks = snap['tasks'] as List;
      expect(tasks, hasLength(1));
      expect((tasks.single as Map)['conversationId'], 'c-a');
      expect((tasks.single as Map)['title'], '请假邮件');
      expect((tasks.single as Map)['detail'], '两个模型正在回答…');
      expect((snap['labels'] as Map)['multi'], '1 个对话正在回复');
    });

    test('两个不同的对话才算两个', () async {
      final coordinator = await make();
      await start(coordinator, 'run-claude', 'c-a');
      await start(coordinator, 'run-gpt', 'c-a');
      await start(coordinator, 'run-other', 'c-b');
      await coordinator.flush();
      final snap = lastSync();
      expect(snap['tasks'] as List, hasLength(2));
      expect((snap['labels'] as Map)['multi'], '2 个对话正在回复');
    });

    test('两个都完成：只发一条完成通知，等第二个结束才发', () async {
      final coordinator = await make();
      await start(coordinator, 'run-claude', 'c-a');
      await start(coordinator, 'run-gpt', 'c-a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);

      await coordinator.finish('run-gpt', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(completions(), isEmpty, reason: '另一个还在写');
      // 前台服务还在：任务清单里还有这个对话，这会儿只剩一路
      var tasks = lastSync()['tasks'] as List;
      expect(tasks, hasLength(1));
      expect((tasks.single as Map)['detail'], isNot('两个模型正在回答…'));
      expect(lastSync()['terminal'], isNull);

      await coordinator.finish('run-claude', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(completions(), hasLength(1));
      final args = completions().single.arguments as Map;
      expect(args['conversationId'], 'c-a');
      expect(args['title'], '请假邮件');
      expect(args['body'], '两个回答都好了');
      tasks = lastSync()['tasks'] as List;
      expect(tasks, isEmpty);
    });

    test('一成一败：一条通知，说清楚一个好了、另一个没成功', () async {
      final coordinator = await make();
      await start(coordinator, 'run-claude', 'c-a');
      await start(coordinator, 'run-gpt', 'c-a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('run-gpt', BackgroundTaskOutcome.failed);
      await coordinator.finish('run-claude', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(completions(), hasLength(1));
      expect((completions().single.arguments as Map)['body'], '1 个回答好了，另一个没成功');
      expect((lastSync()['terminal'] as Map)['outcome'], 'completed');
    });

    test('先成后败也一样是一条', () async {
      final coordinator = await make();
      await start(coordinator, 'run-claude', 'c-a');
      await start(coordinator, 'run-gpt', 'c-a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('run-claude', BackgroundTaskOutcome.completed);
      await coordinator.finish('run-gpt', BackgroundTaskOutcome.failed);
      await coordinator.flush();
      expect(completions(), hasLength(1));
      expect((completions().single.arguments as Map)['body'], '1 个回答好了，另一个没成功');
    });

    test('两个都失败：一条，用原来的失败文案', () async {
      final coordinator = await make();
      await start(coordinator, 'run-claude', 'c-a');
      await start(coordinator, 'run-gpt', 'c-a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('run-claude', BackgroundTaskOutcome.failed);
      await coordinator.finish('run-gpt', BackgroundTaskOutcome.failed);
      await coordinator.flush();
      expect(completions(), hasLength(1));
      expect(
        (completions().single.arguments as Map)['body'],
        l10n.backgroundFailed,
      );
    });

    test('停止（两路都取消）：不发完成通知', () async {
      final coordinator = await make();
      await start(coordinator, 'run-claude', 'c-a');
      await start(coordinator, 'run-gpt', 'c-a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('run-gpt', BackgroundTaskOutcome.cancelled);
      await coordinator.finish('run-claude', BackgroundTaskOutcome.cancelled);
      await coordinator.flush();
      expect(completions(), isEmpty);
    });

    test('人在应用里：不发完成通知（和只问一个时一样）', () async {
      final coordinator = await make();
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await start(coordinator, 'run-claude', 'c-a');
      await start(coordinator, 'run-gpt', 'c-a');
      await coordinator.finish('run-gpt', BackgroundTaskOutcome.completed);
      await coordinator.finish('run-claude', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(completions(), isEmpty);
    });

    test('通知上的“停止回复”：原生侧只知道一个任务编号，两路都被叫停', () async {
      final coordinator = await make();
      final cancelled = <String>[];
      await start(
        coordinator,
        'run-claude',
        'c-a',
        cancel: () async => cancelled.add('claude'),
      );
      await start(
        coordinator,
        'run-gpt',
        'c-a',
        cancel: () async => cancelled.add('gpt'),
      );
      await start(
        coordinator,
        'run-other',
        'c-b',
        cancel: () async => cancelled.add('other'),
      );
      await coordinator.flush();
      final ids = [
        for (final task in lastSync()['tasks'] as List)
          if ((task as Map)['conversationId'] == 'c-a') task['id'] as String,
      ];
      expect(ids, hasLength(1));
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('cancelTasks', {'ids': ids}),
            ),
            (_) {},
          );
      await Future<void>.delayed(Duration.zero);
      expect(cancelled.toSet(), {'claude', 'gpt'});
    });

    test('只问一个模型：完成通知和以前一样', () async {
      final coordinator = await make();
      await start(coordinator, 'run-claude', 'c-a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('run-claude', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(completions(), hasLength(1));
      expect(
        (completions().single.arguments as Map)['body'],
        l10n.backgroundCompleted,
      );
    });

    test('同一个对话紧接着的下一轮不受上一轮影响', () async {
      final coordinator = await make();
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await start(coordinator, 'r1-claude', 'c-a');
      await start(coordinator, 'r1-gpt', 'c-a');
      await coordinator.finish('r1-claude', BackgroundTaskOutcome.completed);
      await coordinator.finish('r1-gpt', BackgroundTaskOutcome.completed);
      // 下一轮只问了一个
      await start(coordinator, 'r2-claude', 'c-a');
      await coordinator.finish('r2-claude', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(completions(), hasLength(2));
      expect(
        (completions().last.arguments as Map)['body'],
        l10n.backgroundCompleted,
      );
    });
  });
}

/// 和网络层抛出来的一样的文字（AipUpstreamErrors 按文字认）。
class HttpExceptionLike implements Exception {
  const HttpExceptionLike(this.message);
  final String message;
  @override
  String toString() => 'HttpException: $message';
}
