// 语音输入接进上游的录音 / 输入栏之后的行为（0.2.0）：
//   上半：AsrProvider（上游的录音状态机）+ 我们的协议层 + 假语音中转 + 假麦克风；
//   下半：真实的输入栏——点麦克风、边说边出字、说完文字留在输入框不发送、取消丢弃、各种提示。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_asr.dart';
import 'package:Kelivo/aip/aip_bt_mic.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/models/chat_input_data.dart';
import 'package:Kelivo/core/providers/asr_provider.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/asr/asr_audio_capture.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/snackbar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';
import 'fake_asr_server.dart';
import 'fake_gateway.dart';

const _key = 'sk-claude-0123456789abcdef';

/// 假麦克风：测试自己决定什么时候“说话”。
class _FakeCapture implements AsrAudioCapture {
  bool permission = true;
  int? rate;
  bool started = false, stopped = false, cancelled = false, disposed = false;
  StreamController<Uint8List>? _controller;

  @override
  Future<bool> hasPermission() async => permission;

  @override
  Future<Stream<Uint8List>> start({required int sampleRate}) async {
    rate = sampleRate;
    started = true;
    return (_controller = StreamController<Uint8List>()).stream;
  }

  /// 说 [chunks] 块（每块 4096 字节，和真的录音组件一样）。
  void speak(int chunks) {
    for (var i = 0; i < chunks; i++) {
      _controller?.add(Uint8List(4096));
    }
  }

  @override
  Future<void> stop() async {
    stopped = true;
    await _controller?.close();
  }

  @override
  Future<void> cancel() async {
    cancelled = true;
    await _controller?.close();
  }

  @override
  Future<void> dispose() async => disposed = true;
}

String _cred() => _key;

/// 内存里的“语音中转”这一头：记下 App 发来的东西，测试用它往回发事件。
/// 输入栏的用例用它代替真的套接字——界面测试里时间是假的，真的网络事件和动画凑不到一起。
class _Peer {
  final List<Map<String, dynamic>> texts = <Map<String, dynamic>>[];
  final List<int> frames = <int>[];
  final StreamController<dynamic> toApp = StreamController<dynamic>();
  bool closedByApp = false;
  int _seq = 0;
  late final _MemorySocket socket = _MemorySocket(this);

  void _send(Map<String, dynamic> event) {
    if (!toApp.isClosed) toApp.add(jsonEncode(event));
  }

  void ready() => _send({
    'type': 'ready',
    'v': 1,
    'sid': 'mem',
    'max_seconds': 60,
    'quota_left_seconds': 3600,
  });
  void partial(int sentence, String text) => _send({
    'type': 'partial',
    'seq': ++_seq,
    'sentence': sentence,
    'text': text,
  });
  void finalText(int sentence, String text) => _send({
    'type': 'final',
    'seq': ++_seq,
    'sentence': sentence,
    'text': text,
  });
  void done(String reason, {String? message}) {
    _send({'type': 'done', 'reason': reason, 'message': ?message});
    toApp.close();
  }

  void error(String code) {
    _send({'type': 'error', 'code': code, 'message': '服务端原文'});
    toApp.close();
  }

  bool got(String type) => texts.any((t) => t['type'] == type);
}

class _MemorySocket extends Stream<dynamic> implements WebSocket {
  _MemorySocket(this.peer);
  final _Peer peer;

  @override
  Duration? pingInterval;

  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => peer.toApp.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(dynamic data) {
    if (data is String) {
      peer.texts.add(jsonDecode(data) as Map<String, dynamic>);
    } else if (data is List<int>) {
      peer.frames.add(data.length);
    }
  }

  @override
  Future<dynamic> close([int? code, String? reason]) async {
    peer.closedByApp = true;
    if (!peer.toApp.isClosed) await peer.toApp.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeAsrServer server;
  late _FakeCapture capture;
  Future<void> Function(FakeAsrConnection) script = (c) async => c.ready();

  AsrProvider provider() => AsrProvider(
    audioCaptureFactory: () => capture,
    cloudSessionStarter: (_) =>
        AipAsrSession.open(credentialProvider: _cred, appVersion: '0.2.0'),
  );

  group('录音状态机 + 协议层', () {
    setUp(() async {
      capture = _FakeCapture();
      script = (c) async => c.ready();
      server = await FakeAsrServer.start((c) => script(c));
      server.install();
    });
    tearDown(() => server.close());

    Future<void> settle([int ms = 120]) =>
        Future<void>.delayed(Duration(milliseconds: ms));

    test('开始 → 边说边出字 → 说完：16k 采样，文字逐步更新，结束后回到空闲', () async {
      final asr = provider();
      addTearDown(asr.dispose);
      await asr.start(AipAsrOptions.instance);
      expect(asr.state, AsrSessionState.listening);
      expect(capture.rate, 16000);
      final c = await server.connection(0);
      capture.speak(5);
      await c.until(() => c.frames.length == 3);
      c.partial(0, '今天');
      c.partial(0, '今天天气');
      await settle();
      expect(asr.transcript, '今天天气');
      c.finalText(0, '今天天气不错。');
      c.partial(1, '我们');
      await settle();
      expect(asr.transcript, '今天天气不错。我们');

      final finishing = asr.finish();
      await c.text('stop');
      expect(capture.stopped, isTrue, reason: '先停麦克风，再告诉服务端说完了');
      c.finalText(1, '我们出去走走。');
      await c.done('stop');
      expect(await finishing, '今天天气不错。我们出去走走。');
      expect(asr.state, AsrSessionState.idle);
      expect(asr.transcript, '今天天气不错。我们出去走走。');
      expect(capture.disposed, isTrue);
      expect(asr.takeNotice(), isNull);
    });

    test('一开始就被拒（余额不足）：麦克风根本没打开，错误带着错误码', () async {
      script = (c) async => c.error('insufficient_balance', 4001);
      final asr = provider();
      addTearDown(asr.dispose);
      await expectLater(
        asr.start(AipAsrOptions.instance),
        throwsA(isA<AipAsrException>()),
      );
      expect(asr.state, AsrSessionState.error);
      expect(asr.errorObject, isA<AipAsrException>());
      expect(
        (asr.errorObject! as AipAsrException).code,
        'insufficient_balance',
      );
      expect(asr.error, contains('充值或续费'));
      expect(capture.started, isFalse);
      asr.clearError();
      expect(asr.state, AsrSessionState.idle);
      expect(asr.errorObject, isNull);
    });

    test('说到一半出错（upstream）：停麦克风，已经识别的文字还在', () async {
      final asr = provider();
      addTearDown(asr.dispose);
      await asr.start(AipAsrOptions.instance);
      final c = await server.connection(0);
      c.finalText(0, '前半段。');
      c.partial(1, '后半');
      await settle();
      await c.error('upstream', 1011);
      await settle(200);
      expect(asr.state, AsrSessionState.error);
      expect((asr.errorObject! as AipAsrException).code, 'upstream');
      expect(asr.transcript, '前半段。后半');
      expect(capture.cancelled, isTrue);
      expect(capture.disposed, isTrue);
    });

    test('说到一半断线：同样保留文字，报“连接断开”', () async {
      final asr = provider();
      addTearDown(asr.dispose);
      await asr.start(AipAsrOptions.instance);
      final c = await server.connection(0);
      c.finalText(0, '已经说了一句。');
      await settle();
      await c.close(1001);
      await settle(250);
      expect(asr.state, AsrSessionState.error);
      expect((asr.errorObject! as AipAsrException).code, 'disconnected');
      expect(asr.transcript, '已经说了一句。');
      expect(capture.cancelled, isTrue);
    });

    for (final reason in [
      'max_duration',
      'daily_quota',
      'budget_exhausted',
      'idle',
    ]) {
      test('服务端自动结束（$reason）：不算出错，停麦克风，文字留着，给一句提示', () async {
        final asr = provider();
        addTearDown(asr.dispose);
        await asr.start(AipAsrOptions.instance);
        final c = await server.connection(0);
        c.finalText(0, '说到这里');
        await settle();
        await c.done(reason, message: '服务端的说明');
        await settle(250);
        expect(asr.state, AsrSessionState.idle);
        expect(asr.error, isNull);
        expect(asr.transcript, '说到这里');
        expect(capture.cancelled, isTrue);
        final notice = asr.takeNotice();
        expect(notice!.reason, reason);
        expect(notice.message, isNotEmpty);
        expect(asr.takeNotice(), isNull, reason: '提示只给一次');
      });
    }

    test('取消：告诉服务端不要结果，文字清掉', () async {
      final asr = provider();
      addTearDown(asr.dispose);
      await asr.start(AipAsrOptions.instance);
      final c = await server.connection(0);
      c.partial(0, '说错了');
      await settle();
      await asr.cancel();
      await c.text('cancel');
      expect(asr.state, AsrSessionState.idle);
      expect(asr.transcript, '');
      expect(capture.cancelled, isTrue);
    });

    test('没有麦克风权限：不连服务器', () async {
      capture.permission = false;
      final asr = provider();
      addTearDown(asr.dispose);
      await expectLater(
        asr.start(AipAsrOptions.instance),
        throwsA(isA<StateError>()),
      );
      expect(asr.state, AsrSessionState.error);
      expect(asr.error, contains('Microphone permission'));
      expect(server.connections, isEmpty);
    });

    test('登录后显示麦克风，服务端拒绝后仍可重试', () async {
      final gw = FakeGateway()..keyModels[_key] = ['claude-opus-5-5'];
      final previous = AipSession.instance;
      addTearDown(() => AipSession.instance = previous);
      AipSession.instance = AipSession(store: MemoryAipSecureStore());
      final settings = SettingsProvider(
        (await createBusinessTestHarness()).preferences,
      );
      addTearDown(settings.dispose);
      await settings.loaded;
      expect(settings.selectedAsrService, isNull, reason: '没登录');

      final session = AipSession(
        store: MemoryAipSecureStore(),
        api: GatewayApi(client: gw.client()),
      );
      await session.loginWithKeys([_key]);
      AipSession.instance = session;
      expect(settings.selectedAsrService, same(AipAsrOptions.instance));
      expect(provider().canUse(settings.selectedAsrService), isTrue);
    });
  });

  group('输入栏', () {
    late SettingsProvider settings;
    late AssistantProvider assistant;
    late AsrProvider asr;
    late TextEditingController text;
    late List<ChatInputData> sent;
    late List<_Peer> peers;
    void Function(_Peer peer) onConnect = (p) => p.ready();
    AipSession? previousSession;

    setUp(() {
      capture = _FakeCapture();
      onConnect = (p) => p.ready();
      peers = [];
      AipAsrSession.debugConnector = (url, headers) async {
        expect(url.toString(), 'wss://claude-gpt.cc/aip-asr/v1/stream');
        expect(headers['Authorization'], 'Bearer $_key');
        final peer = _Peer();
        peers.add(peer);
        // 等 App 把 start 发出来之后再回
        scheduleMicrotask(() => onConnect(peer));
        return peer.socket;
      };
      debugAipMicrophonePermission = () async => PermissionStatus.granted;
      sent = [];
    });

    tearDown(() {
      AipAsrSession.debugConnector = null;
      debugAipMicrophonePermission = null;
      if (previousSession != null) AipSession.instance = previousSession!;
    });

    /// 界面测试里时间是假的。录音状态机收尾时会等“取消订阅”返回的 Future，
    /// 那个 Future 是系统在假时钟之外建的，得让出一下真的事件循环它才往下走——
    /// 所以每推进一小段假时间之前先让一下。
    Future<void> settle(WidgetTester tester, [int times = 6]) async {
      for (var i = 0; i < times; i++) {
        await tester.runAsync(() async {});
        await tester.pump(const Duration(milliseconds: 80));
      }
    }

    /// 让提示条和各种收尾的计时器走完。
    Future<void> finishUp(WidgetTester tester) async {
      await tester.pump(const Duration(seconds: 9));
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> open(
      WidgetTester tester, {
      String initial = '',
      bool claudeKey = true,
      Future<bool> Function()? onLongPressSend,
    }) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        final gw = FakeGateway()
          ..keyModels[_key] = [claudeKey ? 'claude-opus-5-5' : 'gpt-6.1-sol'];
        final session = AipSession(
          store: MemoryAipSecureStore(),
          api: GatewayApi(client: gw.client()),
        );
        await session.loginWithKeys([_key]);
        previousSession = AipSession.instance;
        AipSession.instance = session;
        settings = SettingsProvider(createBusinessTestPreferences());
        await settings.loaded;
      });
      assistant = AssistantProvider(
        preferences: createBusinessTestPreferences(),
      );
      asr = AsrProvider(
        audioCaptureFactory: () => capture,
        cloudSessionStarter: (_) => AipAsrSession.open(appVersion: '0.2.0'),
      );
      text = TextEditingController(text: initial);
      final focus = FocusNode();
      addTearDown(settings.dispose);
      addTearDown(assistant.dispose);
      addTearDown(asr.dispose);
      addTearDown(text.dispose);
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: settings),
            ChangeNotifierProvider.value(value: assistant),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) =>
                AppSnackBarOverlay(child: child ?? const SizedBox.shrink()),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ChatInputBar(
                  controller: text,
                  focusNode: focus,
                  mediaController: ChatInputBarController(),
                  asrProvider: asr,
                  sendButtonTooltip: '发送',
                  onLongPressSend: onLongPressSend,
                  onSend: (input) async {
                    sent.add(input);
                    return ChatInputSubmissionResult.sent;
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    final mic = find.byTooltip('语音输入');
    final recording = find.byKey(const ValueKey('voice'));
    final done = find.byKey(const ValueKey('aip-voice-done'));
    final cancel = find.byTooltip('取消录音');

    testWidgets('检查语音服务等待 ready，不启动录音，也不发送音频', (tester) async {
      await open(tester);
      await tester.runAsync(() async {
        await AipAsrSession.checkAccess();
        expect(peers.last.frames, isEmpty);
        expect(peers.last.got('cancel'), isTrue);
        onConnect = (peer) => peer.error('not_enabled');
        await expectLater(
          AipAsrSession.checkAccess(),
          throwsA(
            isA<AipAsrException>().having((e) => e.code, 'code', 'not_enabled'),
          ),
        );
      });
      expect(capture.started, isFalse);
      expect(asr.isActive, isFalse);
    });

    Future<_Peer> startRecording(WidgetTester tester) async {
      await tester.tap(mic);
      await settle(tester);
      expect(asr.isListening, isTrue);
      expect(recording, findsOneWidget);
      return peers.last;
    }

    // ---------------------------------------------------------------- 0.2.4 按住说话（微信式）

    final holdLayer = find.byKey(const ValueKey('aip-hold-layer'));
    final panel = find.byKey(const ValueKey('aip-hold-panel'));
    final panelLabel = find.byKey(const ValueKey('aip-hold-label'));

    /// 按住空输入框，等长按识别出来、连上语音服务。返回手指和语音服务那一头。
    Future<(TestGesture, _Peer)> holdInput(WidgetTester tester) async {
      expect(holdLayer, findsOneWidget);
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester);
      expect(asr.isListening, isTrue);
      expect(panel, findsOneWidget);
      return (finger, peers.last);
    }

    /// 往“转文字”那边（上滑的同时朝屏幕中间横移）要挪的量。
    Offset toTextShift(WidgetTester tester) {
      final x = tester.getCenter(holdLayer).dx;
      final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
      return Offset(x < width / 2 ? 110 : -110, -130);
    }

    String panelText(WidgetTester tester) => tester
        .widget<Text>(find.byKey(const ValueKey('aip-hold-text')))
        .data!;

    testWidgets('按住空输入框：大面板边说边出字，松手等最后一句定稿后发出去；第一次有引导', (tester) async {
      await open(tester);
      // 第一次：输入框里是引导语
      expect(find.text('按住输入框说话，松手发送，上滑取消'), findsOneWidget);
      final (finger, peer) = await holdInput(tester);
      expect(find.text('松开 发送'), findsOneWidget);
      expect(settings.aipHoldTalkHintSeen, isTrue);
      capture.speak(5);
      peer.partial(0, '今天天气');
      await settle(tester, 2);
      expect(panelText(tester), '今天天气');
      peer.partial(0, '今天天气不错');
      await settle(tester, 2);
      expect(panelText(tester), '今天天气不错');
      await finger.up();
      await settle(tester, 2);
      expect(panel, findsNothing);
      expect(peer.got('stop'), isTrue);
      expect(sent, isEmpty, reason: '最后一句还没定稿，先等');
      peer.finalText(0, '今天天气不错。');
      peer.done('stop');
      await settle(tester);
      expect(sent, hasLength(1));
      expect(sent.single.text, '今天天气不错。');
      expect(asr.isActive, isFalse);
      // 用过一次之后换回平常的提示
      expect(find.text('按住输入框说话，松手发送，上滑取消'), findsNothing);
      await finishUp(tester);
    });

    testWidgets('按住说话：上滑松手 = 取消，什么都不发、输入框还是空的', (tester) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '不要了');
      await settle(tester, 2);
      await finger.moveBy(const Offset(0, -130));
      await tester.pump();
      expect(find.text('松开 取消'), findsOneWidget);
      expect(find.text('松开取消'), findsOneWidget);
      await finger.up();
      await settle(tester);
      expect(panel, findsNothing);
      expect(peer.got('cancel'), isTrue);
      expect(sent, isEmpty);
      expect(text.text, '');
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    testWidgets('按住说话：滑到“转文字”松手 = 文字留在输入框、不发送、可以接着改', (tester) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '先记下来');
      await settle(tester, 2);
      await finger.moveBy(toTextShift(tester));
      await tester.pump();
      expect(find.text('松开 转文字（不发送）'), findsOneWidget);
      await finger.up();
      await settle(tester, 2);
      expect(peer.got('stop'), isTrue);
      peer.finalText(0, '先记下来。');
      peer.done('stop');
      await settle(tester);
      expect(sent, isEmpty);
      expect(text.text, '先记下来。');
      expect(asr.isActive, isFalse);
      // 进入编辑
      await tester.enterText(find.byType(EditableText).first, '${text.text}再改改');
      expect(text.text, '先记下来。再改改');
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('按住说话：不到 0.6 秒就松手 → “说话时间太短”，不发', (tester) async {
      await open(tester);
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 2); // 合计约 0.48 秒
      expect(panel, findsOneWidget);
      await finger.up();
      await settle(tester, 2);
      expect(find.text('说话时间太短'), findsOneWidget);
      expect(panel, findsNothing);
      expect(sent, isEmpty);
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    testWidgets('按住说话：“太短”从手指按下算——按下约 0.8 秒（开始录音后才 0.5 秒）松手照常发送', (tester) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester); // 按下后约 0.8 秒
      await finger.up();
      await settle(tester, 2);
      expect(find.text('说话时间太短'), findsNothing);
      expect(peer.got('stop'), isTrue);
      peer.finalText(0, '好。');
      peer.done('stop');
      await settle(tester);
      expect(sent, hasLength(1));
      expect(sent.single.text, '好。');
      await finishUp(tester);
    });

    testWidgets('按住说话：松手后最后一句 2 秒都没定稿 → 发已经出来的文字', (tester) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '网络有点慢');
      await settle(tester, 2);
      await finger.up();
      await settle(tester, 2);
      expect(peer.got('stop'), isTrue);
      expect(sent, isEmpty);
      // 服务那边一直不回 final / done
      for (var i = 0; i < 4; i++) {
        await settle(tester, 6);
      }
      expect(sent, hasLength(1));
      expect(sent.single.text, '网络有点慢');
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    testWidgets('按住说话：什么都没识别出来 → 不发，提示没听到', (tester) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await finger.up();
      await settle(tester, 2);
      peer.done('stop');
      await settle(tester);
      expect(sent, isEmpty);
      expect(text.text, '');
      expect(find.text('没有识别到内容，这次没有发送'), findsOneWidget);
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    testWidgets('输入框有文字 / 正在打字时：没有按住说话这一层，长按照旧（选字、粘贴）', (tester) async {
      await open(tester, initial: '已经写了一半');
      expect(holdLayer, findsNothing);
      await tester.longPress(find.byType(EditableText).first);
      await settle(tester, 2);
      expect(asr.isActive, isFalse);
      expect(panel, findsNothing);
      // 长按把输入框点进去了（在打字）：清空了也还是留给粘贴
      text.clear();
      await tester.pump();
      expect(holdLayer, findsNothing);
      // 收起键盘（不在打字）、输入框是空的：又可以按住说话
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      expect(holdLayer, findsOneWidget);
      // 点一下 = 进入打字（键盘弹出来），这时长按留给粘贴
      await tester.tap(holdLayer);
      await tester.pump();
      expect(holdLayer, findsNothing);
      await finishUp(tester);
    });

    testWidgets('按住麦克风和按住输入框是同一条路：松手发送、上滑取消', (tester) async {
      await open(tester);
      for (final cancelIt in [true, false]) {
        final finger = await tester.startGesture(tester.getCenter(mic));
        await tester.pump(const Duration(milliseconds: 650));
        await settle(tester);
        expect(asr.isListening, isTrue);
        expect(panel, findsOneWidget);
        final peer = peers.last;
        peer.partial(0, '麦克风');
        await settle(tester, 2);
        if (cancelIt) {
          await finger.moveBy(const Offset(0, -130));
          await tester.pump();
          expect(panelLabel, findsOneWidget);
          expect(find.text('松开 取消'), findsOneWidget);
        }
        await finger.up();
        await settle(tester, 2);
        if (!cancelIt) {
          peer.finalText(0, '麦克风。');
          peer.done('stop');
        }
        await settle(tester);
        expect(sent.map((s) => s.text), cancelIt ? isEmpty : ['麦克风。']);
        expect(asr.isActive, isFalse);
      }
      await finishUp(tester);
    });

    testWidgets('点麦克风（不按住）还是原来的：开始 → 完成，文字留在输入框不发送（读屏也用这条）', (tester) async {
      await open(tester);
      final peer = await startRecording(tester);
      expect(panel, findsNothing, reason: '点按方式不弹按住的大面板');
      peer.partial(0, '点按');
      await settle(tester, 2);
      await tester.tap(done);
      await settle(tester, 2);
      peer.finalText(0, '点按。');
      peer.done('stop');
      await settle(tester);
      expect(text.text, '点按。');
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('读屏打开时：不加按住说话这一层（用麦克风按钮）', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await open(tester);
      expect(holdLayer, findsNothing);
      expect(mic, findsOneWidget);
      await finishUp(tester);
    });

    testWidgets('长按发送键（对比的单句入口）不受按住说话影响', (tester) async {
      var longPressed = 0;
      await open(
        tester,
        initial: '问两个模型',
        onLongPressSend: () async {
          longPressed++;
          return false;
        },
      );
      await tester.longPress(find.byTooltip('发送'));
      await settle(tester, 2);
      expect(longPressed, 1);
      expect(asr.isActive, isFalse);
      expect(panel, findsNothing);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('有麦克风按钮；点一下开始，边说边把字写进输入框（接在原有文字后面）；说完不发送', (tester) async {
      await open(tester, initial: '帮我看一下：');
      expect(mic, findsOneWidget);
      final peer = await startRecording(tester);
      expect(capture.started, isTrue);
      expect(peer.texts.first['type'], 'start');
      // 录音时只有“取消”和“完成”两个按钮，没有“发送”，也没有“存为音频”
      expect(cancel, findsOneWidget);
      expect(done, findsOneWidget);
      expect(find.byTooltip('转文字并发送'), findsNothing);
      expect(find.byTooltip('停止并存为音频'), findsNothing);

      capture.speak(5);
      await settle(tester, 2);
      expect(peer.frames, [6400, 6400, 6400]);

      peer.partial(0, '今天');
      await settle(tester, 2);
      expect(text.text, '帮我看一下：今天');
      peer.partial(0, '今天的日程');
      await settle(tester, 2);
      expect(text.text, '帮我看一下：今天的日程');
      peer.finalText(0, '今天的日程。');
      peer.partial(1, '还有');
      await settle(tester, 2);
      expect(text.text, '帮我看一下：今天的日程。还有');

      // 说完：点“完成”
      await tester.tap(done);
      await settle(tester, 2);
      expect(peer.got('stop'), isTrue);
      expect(capture.stopped, isTrue);
      peer.finalText(1, '还有明天的。');
      peer.done('stop');
      await settle(tester);
      // 文字留在输入框里，可以再改；没有发出去
      expect(text.text, '帮我看一下：今天的日程。还有明天的。');
      expect(sent, isEmpty);
      expect(recording, findsNothing);
      expect(mic, findsOneWidget);
      expect(asr.isActive, isFalse);
      await tester.enterText(find.byType(EditableText).first, '${text.text}谢谢');
      expect(text.text, endsWith('谢谢'));
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('取消：输入框回到开始说话之前的样子', (tester) async {
      await open(tester, initial: '原来的字');
      final peer = await startRecording(tester);
      peer.partial(0, '说错了的话');
      await settle(tester, 2);
      expect(text.text, '原来的字说错了的话');
      await tester.tap(cancel);
      await settle(tester);
      expect(text.text, '原来的字');
      expect(recording, findsNothing);
      expect(peer.got('cancel'), isTrue);
      expect(peer.got('stop'), isFalse);
      expect(capture.cancelled, isTrue);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('一开始就被拒（余额不足）：不进入录音，提示充值；输入框不动', (tester) async {
      onConnect = (p) => p.error('insufficient_balance');
      await open(tester, initial: '原来的字');
      await tester.tap(mic);
      await settle(tester);
      expect(find.textContaining('充值或续费'), findsOneWidget);
      // 我们自己的说明原样显示：不套“语音识别失败：”的壳，也不是服务端的原文
      expect(find.textContaining('语音识别失败'), findsNothing);
      expect(find.textContaining('服务端原文'), findsNothing);
      expect(recording, findsNothing);
      expect(capture.started, isFalse);
      expect(text.text, '原来的字');
      expect(mic, findsOneWidget, reason: '余额不足不会把麦克风按钮收起来');
      await finishUp(tester);
    });

    testWidgets('说到一半出错：退出录音，已经识别的文字留在输入框，提示再试', (tester) async {
      await open(tester);
      final peer = await startRecording(tester);
      peer.finalText(0, '前面这句留着。');
      peer.partial(1, '后面半');
      await settle(tester, 2);
      peer.error('upstream');
      await settle(tester);
      expect(recording, findsNothing);
      expect(text.text, '前面这句留着。后面半');
      expect(find.textContaining('语音识别服务出了点问题'), findsOneWidget);
      expect(capture.cancelled, isTrue);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('到时长上限自动结束：文字留着，给一句说明（不是报错）', (tester) async {
      await open(tester);
      final peer = await startRecording(tester);
      peer.finalText(0, '说了很久的一段话');
      await settle(tester, 2);
      peer.done('max_duration', message: 'x');
      await settle(tester);
      expect(recording, findsNothing);
      expect(text.text, '说了很久的一段话');
      expect(find.textContaining('时长上限'), findsOneWidget);
      expect(find.textContaining('没有识别到语音'), findsNothing);
      expect(capture.cancelled, isTrue);
      await finishUp(tester);
    });

    testWidgets('什么都没说就点完成：提示没有识别到语音，输入框不变', (tester) async {
      await open(tester, initial: '原来的字');
      final peer = await startRecording(tester);
      await tester.tap(done);
      await settle(tester, 2);
      peer.done('stop');
      await settle(tester);
      expect(text.text, '原来的字');
      expect(find.textContaining('没有识别到语音'), findsOneWidget);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('只登录了 GPT 密钥：语音输入照样能用，握手带的是 GPT 那把', (tester) async {
      // open() 里登录用的 _key 这次只对应 GPT 的模型；连接时核对的就是 Bearer _key
      await open(tester, claudeKey: false);
      expect(AipSession.instance.keyFor(AipApp.claude), isEmpty);
      expect(AipSession.instance.keyFor(AipApp.gpt), _key);
      expect(mic, findsOneWidget);
      final peer = await startRecording(tester);
      peer.finalText(0, '用 GPT 密钥也能说话。');
      await settle(tester, 2);
      await tester.tap(done);
      await settle(tester, 2);
      peer.done('stop');
      await settle(tester);
      expect(text.text, '用 GPT 密钥也能说话。');
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('一把可用的密钥都没有：麦克风按钮还在，点了给说明；不问权限、不连服务器', (tester) async {
      var asked = 0;
      debugAipMicrophonePermission = () async {
        asked++;
        return PermissionStatus.granted;
      };
      AipAsrSession.debugCredential = () => '';
      addTearDown(() => AipAsrSession.debugCredential = null);
      await open(tester);
      expect(mic, findsOneWidget);
      await tester.tap(mic);
      await settle(tester);
      expect(find.textContaining('一把可用的都没有'), findsOneWidget);
      expect(asked, 0, reason: '没有密钥就不去申请录音权限');
      expect(peers, isEmpty);
      expect(capture.started, isFalse);
      expect(recording, findsNothing);
      expect(asr.isActive, isFalse);
      await finishUp(tester);
      // 只是这次用不了，按钮不收起来（刷新模型列表 / 重新登录后可能就有了）
      expect(mic, findsOneWidget);
    });

    testWidgets('没有录音权限：给说明和“去设置”的入口，不开始录音、不连服务器', (tester) async {
      debugAipMicrophonePermission = () async =>
          PermissionStatus.permanentlyDenied;
      await open(tester);
      await tester.tap(mic);
      await settle(tester);
      expect(find.textContaining('没有麦克风权限'), findsOneWidget);
      expect(
        find.text(
          AppLocalizations.of(
            tester.element(find.byType(ChatInputBar)),
          )!.openSystemSettings,
        ),
        findsOneWidget,
      );
      expect(recording, findsNothing);
      expect(asr.isActive, isFalse);
      expect(peers, isEmpty);
      await finishUp(tester);
    });

    testWidgets('服务端说“语音输入暂时关闭”：提示原因并保留麦克风', (tester) async {
      onConnect = (p) => p.error('service_off');
      await open(tester);
      await tester.tap(mic);
      await settle(tester);
      expect(find.textContaining('暂时关闭'), findsOneWidget);
      await finishUp(tester);
      expect(mic, findsOneWidget);
    });

    testWidgets('蓝牙耳机麦克风的提示：正在录音的输入栏显示，录音不停；没在录音时不显示', (tester) async {
      await open(tester);
      // 没在录音：不显示
      AipAsrAudioCapture.debugEmit(AipBtMicNotice.timeout);
      await settle(tester, 2);
      expect(find.textContaining('手机自己的麦克风'), findsNothing);

      final peer = await startRecording(tester);
      AipAsrAudioCapture.debugEmit(AipBtMicNotice.lost);
      await settle(tester, 2);
      expect(find.textContaining('蓝牙耳机断开了'), findsOneWidget);
      expect(asr.isListening, isTrue, reason: '只是提示，录音没有停');
      expect(recording, findsOneWidget);
      expect(peer.got('cancel'), isFalse);
      await tester.tap(cancel);
      await settle(tester);
      await finishUp(tester);
    });

    testWidgets('应用退到后台：语音输入停掉，已经识别的文字留着；只是暂时失去焦点不打断', (tester) async {
      await open(tester);
      final peer = await startRecording(tester);
      peer.finalText(0, '说到一半切走了');
      await settle(tester, 2);
      // 暂时失去焦点（下拉通知栏、系统对话框）：不打断
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await settle(tester, 2);
      expect(recording, findsOneWidget);
      expect(asr.isListening, isTrue);
      // 真的退到后台
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await settle(tester);
      expect(asr.isActive, isFalse);
      expect(peer.got('cancel'), isTrue);
      expect(capture.cancelled, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      expect(recording, findsNothing);
      expect(text.text, '说到一半切走了');
      expect(sent, isEmpty);
      await finishUp(tester);
    });
  });
}
