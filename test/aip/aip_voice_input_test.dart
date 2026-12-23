// 语音输入接进上游的录音 / 输入栏之后的行为（0.2.0）：
//   上半：AsrProvider（上游的录音状态机）+ 我们的协议层 + 假语音中转 + 假麦克风；
//   下半：真实的输入栏——点麦克风、边说边出字、说完文字留在输入框不发送、取消丢弃、各种提示。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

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
import 'package:Kelivo/theme/chat_bubble_style.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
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
  int starts = 0;
  StreamController<Uint8List>? _controller;

  /// 现在开着几路（start 之后、stop / cancel 之前）、最多同时开过几路。
  int open = 0;
  int maxOpen = 0;

  /// 按顺序记下 start / stop / cancel。
  final List<String> events = <String>[];

  /// 让 cancel 拖一会儿（模拟真的录音组件关得慢）。
  Duration cancelDelay = Duration.zero;

  /// 说过的块数（每块的内容 = 它的序号）。
  int spoken = 0;

  @override
  Future<bool> hasPermission() async => permission;

  @override
  Future<Stream<Uint8List>> start({required int sampleRate}) async {
    rate = sampleRate;
    started = true;
    starts++;
    events.add('start');
    open++;
    if (open > maxOpen) maxOpen = open;
    return (_controller = StreamController<Uint8List>()).stream;
  }

  /// 说 [chunks] 块（每块 4096 字节，和真的录音组件一样）。
  void speak(int chunks) {
    for (var i = 0; i < chunks; i++) {
      final c = _controller;
      if (c == null || c.isClosed) return;
      c.add(Uint8List(4096)..fillRange(0, 4096, spoken++ % 256));
    }
  }

  @override
  Future<void> stop() async {
    stopped = true;
    events.add('stop');
    if (open > 0) open--;
    await _controller?.close();
  }

  @override
  Future<void> cancel() async {
    cancelled = true;
    events.add('cancel');
    if (cancelDelay > Duration.zero) await Future<void>.delayed(cancelDelay);
    if (open > 0) open--;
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
  // 收到的全部音频（按顺序拼起来）
  final BytesBuilder audio = BytesBuilder();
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

  /// 0.2.12：网络断了——没有 done 也没有 error，连接直接没了。
  void close() {
    if (!toApp.isClosed) toApp.close();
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
      peer.audio.add(data);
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

    test('0.2.13 clearTranscript：定稿后清掉上一次的文字；会话进行中不清', () async {
      final asr = provider();
      addTearDown(asr.dispose);
      await asr.start(AipAsrOptions.instance);
      final c = await server.connection(0);
      c.finalText(0, '上一次。');
      await settle();
      expect(asr.transcript, '上一次。');
      // 会话进行中：clearTranscript 不动它
      asr.clearTranscript();
      expect(asr.transcript, '上一次。');
      final finishing = asr.finish();
      await c.text('stop');
      await c.done('stop');
      expect(await finishing, '上一次。');
      expect(asr.state, AsrSessionState.idle);
      expect(asr.transcript, '上一次。', reason: '定稿后文字留给调用方读');
      var notified = 0;
      asr.addListener(() => notified++);
      asr.clearTranscript();
      expect(asr.transcript, '');
      expect(notified, 1, reason: '清掉后通知一次，浮层跟着变回空态');
      asr.clearTranscript();
      expect(notified, 1, reason: '已经是空的就不再通知');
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

    /// 默认的连接：记下这一头，连上后按 [onConnect] 回应（握手检查密钥）。
    void defaultConnector() {
      AipAsrSession.debugConnector = (url, headers) async {
        expect(url.toString(), 'wss://claude-gpt.cc/aip-asr/v1/stream');
        expect(headers['Authorization'], 'Bearer $_key');
        final peer = _Peer();
        peers.add(peer);
        // 等 App 把 start 发出来之后再回
        scheduleMicrotask(() => onConnect(peer));
        return peer.socket;
      };
    }

    setUp(() {
      capture = _FakeCapture();
      onConnect = (p) => p.ready();
      peers = [];
      defaultConnector();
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
      await tester.pump(const Duration(seconds: 12));
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> open(
      WidgetTester tester, {
      String initial = '',
      bool claudeKey = true,
      Future<bool> Function()? onLongPressSend,
      bool loading = false,
      VoidCallback? onStop,
      VoidCallback? onMore,
      bool wide = false,
      ThemeData? theme,
    }) async {
      // 0.2.11：手机胶囊里删掉了麦克风按钮；点按式语音输入（麦克风）只在平板 / 桌面
      // 两行布局里有，需要点麦克风的用例用 wide: true（1200×800dp，走两行布局）。
      if (wide) {
        tester.view.physicalSize = const Size(2400, 1600);
        tester.view.devicePixelRatio = 2;
      } else {
        tester.view.physicalSize = const Size(1080, 2340);
        tester.view.devicePixelRatio = 3;
      }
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
            theme: theme,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => RepaintBoundary(
              key: const ValueKey('aip-shot-root'),
              child: AppSnackBarOverlay(child: child ?? const SizedBox.shrink()),
            ),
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
                  loading: loading,
                  onStop: onStop,
                  onMore: onMore,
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

    /// 0.2.10：以手机平台（android）跑一段用例，跑完还原。
    Future<void> asPhone(Future<void> Function() body) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await body();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }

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

    final cancelTarget = find.byKey(const ValueKey('aip-hold-cancel'));
    final toTextTarget = find.byKey(const ValueKey('aip-hold-totext'));
    final dome = find.byKey(const ValueKey('aip-hold-dome'));

    /// 按住空输入框，等长按识别出来、连上语音服务。返回手指和语音服务那一头。
    /// 0.2.9：“太短”阈值 1 秒（从手指按下算），这里按住够 1 秒再交给用例。
    Future<(TestGesture, _Peer)> holdInput(WidgetTester tester) async {
      expect(holdLayer, findsOneWidget);
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester);
      expect(asr.isListening, isTrue);
      expect(panel, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 720));
      return (finger, peers.last);
    }

    /// 按住够 1 秒（不是“太短”）再松手。
    Future<void> holdLongEnough(WidgetTester tester, TestGesture finger) async {
      await tester.pump(const Duration(milliseconds: 900));
      await settle(tester, 1);
      await finger.up();
    }

    /// 手指挪到固定的目标（取消 / 转文字）正中：命中区就是画出来的那个框。
    Future<void> moveToTarget(
      WidgetTester tester,
      TestGesture finger,
      Finder target,
    ) async {
      await finger.moveTo(tester.getCenter(target));
      await tester.pump();
    }

    String panelText(WidgetTester tester) =>
        tester.widget<Text>(find.byKey(const ValueKey('aip-hold-text'))).data!;

    /// 松手过渡时面板上的状态字（“正在发送…” / “已发送” / …）。
    String panelStatus(WidgetTester tester) => tester
        .widget<Text>(find.byKey(const ValueKey('aip-hold-status')))
        .data!;

    /// 收到的音频是不是正好第 0～n-1 块、按顺序、一块不少。
    void expectChunks(_Peer peer, int n) {
      final bytes = peer.audio.toBytes();
      expect(
        bytes.length,
        n * 4096,
        reason: '收到 ${bytes.length ~/ 4096} 块，应该是 $n 块',
      );
      for (var i = 0; i < n; i++) {
        expect(bytes[i * 4096], i % 256, reason: '第 $i 块');
        expect(bytes[i * 4096 + 4095], i % 256, reason: '第 $i 块');
      }
    }

    testWidgets('按住空输入框：大面板边说边出字，松手等最后一句定稿后发出去；第一次有引导', (tester) async {
      await open(tester);
      // 第一次：输入框里是引导语（0.2.9：文案贴近微信“按住 说话 / 松开 发送 / 上滑 取消”）
      expect(find.text('按住 说话，松开 发送，上滑 取消'), findsOneWidget);
      final (finger, peer) = await holdInput(tester);
      expect(find.text('松手 发送'), findsOneWidget);
      expect(find.text('松手 发送 · 上滑 取消'), findsOneWidget);
      expect(settings.aipHoldTalkHintSeen, isTrue);
      capture.speak(5);
      peer.partial(0, '今天天气');
      await settle(tester, 4);
      expect(panelText(tester), '今天天气');
      peer.partial(0, '今天天气不错');
      await settle(tester, 4);
      expect(panelText(tester), '今天天气不错');
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      // 0.2.9：松手后面板不马上消失——先显示“正在发送…”，用户看得清状态
      expect(panel, findsOneWidget);
      expect(panelStatus(tester), '正在发送…');
      expect(peer.got('stop'), isTrue);
      expect(sent, isEmpty, reason: '最后一句还没定稿，先等');
      peer.finalText(0, '今天天气不错。');
      peer.done('stop');
      await settle(tester);
      expect(sent, hasLength(1));
      expect(sent.single.text, '今天天气不错。');
      // 发出去后变成“已发送”，停一下再淡出
      expect(panel, findsOneWidget);
      expect(panelStatus(tester), '已发送');
      expect(panelText(tester), '今天天气不错。');
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(panel, findsNothing);
      expect(asr.isActive, isFalse);
      // 用过一次之后换回平常的提示
      expect(find.text('按住 说话，松开 发送，上滑 取消'), findsNothing);
      await finishUp(tester);
    });

    testWidgets('0.2.10 生成中：仍能按住说话，松手照常发送（交给上层排队）；空输入时右边是停止', (
      tester,
    ) async {
      var stopped = 0;
      await open(tester, loading: true, onStop: () => stopped++);
      // 生成中、输入框空着：按住说话这一层还在，右边是停止键
      expect(holdLayer, findsOneWidget);
      expect(find.byKey(const ValueKey('stop')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('stop')));
      await tester.pump();
      expect(stopped, 1);
      // 生成中按住说话：面板、边说边出字、松手发送都照常
      final (finger, peer) = await holdInput(tester);
      capture.speak(5);
      peer.partial(0, '生成中也能说');
      await settle(tester, 4);
      expect(panelText(tester), '生成中也能说');
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(panelStatus(tester), '正在发送…');
      peer.finalText(0, '生成中也能说。');
      peer.done('stop');
      await settle(tester);
      expect(sent, hasLength(1));
      expect(sent.single.text, '生成中也能说。');
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(panel, findsNothing);
      await finishUp(tester);
    });

    testWidgets('0.2.10 生成中：输入文字后发送键变回发送箭头，点了照常发出（排队）', (tester) async {
      await open(tester, loading: true, onStop: () {});
      expect(find.byKey(const ValueKey('stop')), findsOneWidget);
      await tester.enterText(find.byType(TextField), '接着说');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('send')), findsOneWidget);
      expect(find.byKey(const ValueKey('stop')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('send')));
      await tester.pump();
      expect(sent, hasLength(1));
      expect(sent.single.text, '接着说');
    });

    testWidgets('按住说话：上滑松手 = 取消，什么都不发、输入框还是空的', (tester) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '不要了');
      await settle(tester, 2);
      await moveToTarget(tester, finger, cancelTarget);
      expect(find.text('松手 取消'), findsNWidgets(2), reason: '面板上 + 底部条上');
      expect(find.text('取消'), findsOneWidget, reason: '左侧「取消」胶囊');
      await holdLongEnough(tester, finger);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      // 0.2.11：取消松手先播“文字碎裂飘散”（约 380ms），气泡同步收起，再收掉面板
      expect(
        find.byKey(const ValueKey('aip-hold-shatter')),
        findsOneWidget,
        reason: '取消松手：气泡里的字碎裂飘散',
      );
      expect(panel, findsOneWidget, reason: '碎裂过程中面板还在');
      expect(
        tester.widget<Text>(panelLabel).data,
        '松手 取消',
        reason: '碎裂时标签保持“松手 取消”，不会跳回“松手 发送”',
      );
      expect(find.text('说话中…'), findsNothing, reason: '碎裂时不会闪出“说话中…”');
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump();
      await tester.runAsync(() async {});
      await tester.pump();
      expect(peer.got('cancel'), isTrue, reason: '取消逻辑照常：发 cancel');
      expect(panel, findsNothing, reason: '碎裂结束后面板收掉');
      expect(find.byKey(const ValueKey('aip-hold-shatter')), findsNothing);
      expect(sent, isEmpty);
      expect(text.text, '');
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    testWidgets('按住说话：滑到“转文字”松手 = 文字留在输入框、不发送、可以接着改', (tester) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '先记下来');
      await settle(tester, 4);
      await moveToTarget(tester, finger, toTextTarget);
      expect(find.text('松手 编辑'), findsNWidgets(2), reason: '面板上 + 底部条上（不再带“（不发送）”）');
      expect(find.textContaining('（不发送）'), findsNothing);
      expect(find.text('编辑'), findsOneWidget, reason: '右侧「编辑」胶囊');
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(panel, findsOneWidget);
      expect(panelStatus(tester), '正在转文字…');
      expect(peer.got('stop'), isTrue);
      peer.finalText(0, '先记下来。');
      peer.done('stop');
      await settle(tester);
      expect(panel, findsOneWidget);
      expect(panelStatus(tester), '已转成文字');
      expect(sent, isEmpty);
      expect(text.text, '先记下来。');
      expect(asr.isActive, isFalse);
      // 进入编辑
      await tester.enterText(
        find.byType(EditableText).first,
        '${text.text}再改改',
      );
      expect(text.text, '先记下来。再改改');
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('按住说话：不到 1 秒就松手 → “说话时间太短”，不发', (tester) async {
      await open(tester);
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 2); // 合计约 0.48 秒（不到 1 秒）
      expect(panel, findsOneWidget);
      await finger.up();
      await settle(tester, 4);
      expect(find.text('说话时间太短'), findsOneWidget);
      expect(panel, findsNothing);
      expect(sent, isEmpty);
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    testWidgets('按住说话：“太短”从手指按下算——按下约 1.5 秒（开始录音后才 1.2 秒）松手照常发送', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester); // 按下后约 1.5 秒
      await finger.up();
      await settle(tester, 4);
      expect(find.text('说话时间太短'), findsNothing);
      expect(peer.got('stop'), isTrue);
      peer.finalText(0, '好。');
      peer.done('stop');
      await settle(tester);
      expect(sent, hasLength(1));
      expect(sent.single.text, '好。');
      await finishUp(tester);
    });

    testWidgets('0.2.12 松手后最后一句一直没定稿：不发半句；半句留在输入框，提示网络太慢并带“重试”；重试成功后整段替换半句', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      capture.speak(4);
      peer.partial(0, '网络有点慢');
      await settle(tester, 4);
      expect(panelText(tester), '网络有点慢');
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(peer.got('stop'), isTrue);
      expect(sent, isEmpty);
      // 服务那边一直不回 final / done：还没到 7 秒时先等
      await tester.pump(const Duration(seconds: 6));
      await settle(tester, 1);
      expect(sent, isEmpty, reason: '还在等最后一句，不提前发半句');
      expect(find.text('网络太慢，最后一句没确认，未发送'), findsNothing);
      // 等满 holdFinalWait（7 秒）：半句不算结果，不发送
      await tester.pump(const Duration(seconds: 1));
      await settle(tester, 4);
      expect(sent, isEmpty, reason: '没等到定稿：半句不发');
      expect(text.text, '网络有点慢', reason: '半句留在输入框，用户看得见');
      expect(panel, findsNothing);
      expect(find.text('网络太慢，最后一句没确认，未发送'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(asr.isActive, isFalse);
      expect(capture.cancelled, isTrue, reason: '麦克风已经关了');
      // 重试：整段录音（从按下起 4 块）重新识别
      await settle(tester, 4); // 提示条滑出来再点
      await tester.tap(find.text('重试'));
      await settle(tester, 6);
      final retryPeer = peers.last;
      expect(retryPeer, isNot(same(peer)));
      expect(retryPeer.got('stop'), isTrue);
      expectChunks(retryPeer, 4);
      retryPeer.finalText(0, '网络有点慢。');
      retryPeer.done('stop');
      await settle(tester);
      expect(text.text, '网络有点慢。', reason: '整段替换半句，不接在后面重复');
      expect(sent, isEmpty, reason: '重试的结果放进输入框，等用户确认再发');
      await finishUp(tester);
    });

    testWidgets('0.2.12 松手后最后一句 5 秒才定稿（网络慢但没断）：等得到就发定稿后的整句，不算超时', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      capture.speak(3);
      peer.partial(0, '你是什');
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(peer.got('stop'), isTrue);
      expect(panel, findsOneWidget);
      expect(panelStatus(tester), '正在发送…');
      // 云端过了 5 秒才把最后一句定稿
      await tester.pump(const Duration(seconds: 5));
      await settle(tester, 2);
      expect(sent, isEmpty, reason: '还没定稿：继续等，不把半句发出去');
      expect(panel, findsOneWidget);
      expect(find.text('网络太慢，最后一句没确认，未发送'), findsNothing);
      peer.partial(0, '你是什么');
      await settle(tester, 1);
      peer.finalText(0, '你是什么模型？');
      peer.done('stop');
      await settle(tester);
      expect(sent.map((s) => s.text), ['你是什么模型？'], reason: '发的是定稿后的整句');
      expect(text.text, '');
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    testWidgets('0.2.12 松手后尾音里还在说的话也照样送上去：全部音频按顺序发完才发 stop，一块不丢', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      capture.speak(2);
      await settle(tester, 1);
      await holdLongEnough(tester, finger);
      // 松手后 250ms 尾音里还在录
      capture.speak(2);
      await settle(tester, 4);
      expect(peer.got('stop'), isTrue);
      expect(capture.stopped, isTrue, reason: '尾音之后才停麦克风');
      expectChunks(peer, 4);
      peer.finalText(0, '一二三四。');
      peer.done('stop');
      await settle(tester);
      expect(sent.map((s) => s.text), ['一二三四。']);
      await finishUp(tester);
    });

    testWidgets('0.2.12 松手后、定稿前断线（只出了半句）：不发半句；半句留在输入框，给“重试”，成功后整段替换', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      capture.speak(3);
      peer.partial(0, '前面半句');
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(peer.got('stop'), isTrue);
      expect(panelStatus(tester), '正在发送…');
      peer.close(); // 没有 done 就断了
      await settle(tester, 4);
      expect(sent, isEmpty, reason: '断线前只出了半句：不发');
      expect(text.text, '前面半句');
      expect(panel, findsNothing);
      expect(find.text('网络不好，未发送'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(asr.isActive, isFalse);
      await settle(tester, 4);
      await tester.tap(find.text('重试'));
      await settle(tester, 6);
      final retryPeer = peers.last;
      expectChunks(retryPeer, 3);
      retryPeer.finalText(0, '前面半句后面还有。');
      retryPeer.done('stop');
      await settle(tester);
      expect(text.text, '前面半句后面还有。', reason: '整段替换半句，不重复');
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('0.2.12 按着的时候网络断了但已经出了半句：面板不收、麦克风照录到松手，松手后用完整录音给“重试”，成功后整段替换半句', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      capture.speak(2);
      peer.partial(0, '说了一半');
      await settle(tester, 4);
      expect(panelText(tester), '说了一半');
      peer.close(); // 按着的时候断了
      await settle(tester, 3);
      expect(panel, findsOneWidget, reason: '按着的时候面板不收');
      expect(capture.cancelled, isFalse, reason: '麦克风照录');
      expect(find.text('重试'), findsNothing, reason: '还没松手：先不打扰');
      expect(text.text, '说了一半');
      capture.speak(2);
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(panel, findsNothing);
      expect(find.text('网络不好，未发送'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(capture.cancelled, isTrue, reason: '松手后才关麦克风');
      expect(sent, isEmpty);
      expect(text.text, '说了一半');
      await settle(tester, 4);
      await tester.tap(find.text('重试'));
      await settle(tester, 6);
      final retryPeer = peers.last;
      expectChunks(retryPeer, 4);
      retryPeer.finalText(0, '说了一半接着说完了。');
      retryPeer.done('stop');
      await settle(tester);
      expect(text.text, '说了一半接着说完了。');
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('按住说话：什么都没识别出来 → 不发，提示没听到', (tester) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      peer.done('stop');
      await settle(tester);
      expect(sent, isEmpty);
      expect(text.text, '');
      expect(find.text('没有识别到内容，这次没有发送'), findsOneWidget);
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    // ------------------------------------------------ 0.2.5 按下就开始录（微信式），前几个字不丢

    testWidgets('0.2.5 点一下空输入框：按下就开始录，松手（不是按住）整段丢掉，不连服务、不发音频', (tester) async {
      await open(tester);
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 30));
      expect(capture.started, isTrue, reason: '手指一按下麦克风就开始录');
      capture.speak(1);
      await tester.pump(const Duration(milliseconds: 60));
      await finger.up();
      await settle(tester, 2);
      expect(capture.cancelled, isTrue, reason: '点一下：录的那段丢掉、麦克风关掉');
      expect(capture.disposed, isTrue);
      expect(peers, isEmpty, reason: '点一下不连语音服务');
      expect(asr.isActive, isFalse);
      expect(panel, findsNothing);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('0.2.5 按下就说：连上之前说的也一块不少、按顺序发出去，然后照常发送', (tester) async {
      await open(tester);
      onConnect = (_) {}; // 服务那边先不回 ready（模拟连接 + 验证密钥很慢）
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2); // 按下后马上开口（长按还没识别出来）
      await tester.pump(const Duration(milliseconds: 310));
      expect(panel, findsOneWidget);
      expect(find.text('松手 发送'), findsOneWidget, reason: '已经在录了');
      expect(peers, hasLength(1));
      capture.speak(2); // 还在连
      await settle(tester, 3);
      expect(asr.isListening, isFalse);
      final peer = peers.single;
      peer.ready();
      await settle(tester, 3);
      expect(asr.isListening, isTrue);
      capture.speak(2);
      peer.partial(0, '一二三四五六');
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(peer.got('stop'), isTrue);
      expectChunks(peer, 6);
      peer.finalText(0, '一二三四五六。');
      peer.done('stop');
      await settle(tester);
      expect(sent.map((s) => s.text), ['一二三四五六。']);
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    testWidgets('0.2.5 松手时还没连上：等连上再结束，说过的话照样发出去', (tester) async {
      await open(tester);
      onConnect = (_) {};
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(3);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 4); // 之后再用 holdLongEnough 按住够 1 秒
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(asr.isActive, isTrue, reason: '不因为还没连上就丢掉');
      // 松手 + 尾音后麦克风就停了：之后说的话不再录进去
      expect(capture.stopped, isTrue);
      capture.speak(2);
      final peer = peers.single;
      expect(peer.got('cancel'), isFalse);
      peer.ready();
      await settle(tester, 4);
      expect(peer.got('stop'), isTrue);
      expectChunks(peer, 3);
      peer.finalText(0, '短句。');
      peer.done('stop');
      await settle(tester);
      expect(sent.map((s) => s.text), ['短句。']);
      await finishUp(tester);
    });

    testWidgets('0.2.5 上滑取消 / 太短：从按下就录的那段也一起丢掉', (tester) async {
      await open(tester);
      // 上滑取消
      var finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester);
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await settle(tester);
      expect(capture.cancelled, isTrue);
      expect(peers.last.got('cancel'), isTrue);
      expect(peers.last.got('stop'), isFalse);
      expect(sent, isEmpty);
      expect(asr.isActive, isFalse);
      await finishUp(tester);
      // 太短
      capture.cancelled = false;
      finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 2);
      await finger.up();
      await settle(tester, 4);
      expect(find.text('说话时间太短'), findsOneWidget);
      expect(capture.cancelled, isTrue);
      expect(peers.last.got('stop'), isFalse);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('0.2.5 转文字：从按下就录的那段也在，文字留在输入框不发送', (tester) async {
      await open(tester);
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester);
      final peer = peers.last;
      capture.speak(1);
      await moveToTarget(tester, finger, toTextTarget);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(peer.got('stop'), isTrue);
      expectChunks(peer, 3);
      peer.finalText(0, '记一下。');
      peer.done('stop');
      await settle(tester);
      expect(sent, isEmpty);
      expect(text.text, '记一下。');
      await finishUp(tester);
    });

    // ------------------------------------------------ 0.2.5 反馈：不显示“正在连接”，失败了才说

    final noConnectWords = find.textContaining('连接');

    testWidgets('0.2.5 按住后马上就是录音的样子：连接再慢也不出现“连接”字样，波形和“松开 发送”照常，连上后字接着出', (
      tester,
    ) async {
      await open(tester);
      onConnect = (_) {}; // 服务那边迟迟不回 ready
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      expect(panel, findsOneWidget);
      expect(find.text('松手 发送'), findsOneWidget);
      expect(find.text('说话中…'), findsOneWidget);
      expect(find.text('松手 发送 · 上滑 取消'), findsOneWidget);
      expect(noConnectWords, findsNothing);
      for (var i = 0; i < 3; i++) {
        capture.speak(1);
        await settle(tester, 3);
        expect(asr.isListening, isFalse);
        expect(noConnectWords, findsNothing);
        expect(find.text('松手 发送'), findsOneWidget);
      }
      final peer = peers.single;
      peer.ready();
      await settle(tester, 2);
      peer.partial(0, '连上以后出字');
      await settle(tester, 4);
      expect(panelText(tester), '连上以后出字');
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expectChunks(peer, 5);
      peer.finalText(0, '连上以后出字。');
      peer.done('stop');
      await settle(tester);
      expect(sent.map((s) => s.text), ['连上以后出字。']);
      await finishUp(tester);
    });

    /// 第一次连接一直不回（网络很差），之后的连接正常。
    void hangFirstConnect(List<Completer<WebSocket>> hung) {
      AipAsrSession.debugConnector = (url, headers) {
        if (hung.isEmpty) {
          final c = Completer<WebSocket>();
          hung.add(c);
          return c.future;
        }
        final peer = _Peer();
        peers.add(peer);
        scheduleMicrotask(peer.ready);
        return Future.value(peer.socket);
      };
    }

    testWidgets(
      '0.2.5 一直连不上：松手后不报“连接”，等一会儿提示网络不好、这次没发；点“重试”用留着的录音再识别，文字进输入框不发送',
      (tester) async {
        await open(tester);
        final hung = <Completer<WebSocket>>[];
        hangFirstConnect(hung);
        final finger = await tester.startGesture(tester.getCenter(holdLayer));
        await tester.pump(const Duration(milliseconds: 20));
        capture.speak(2);
        await tester.pump(const Duration(milliseconds: 320));
        await settle(tester, 4);
        capture.speak(1);
        await tester.pump();
        expect(noConnectWords, findsNothing);
        await holdLongEnough(tester, finger);
        await settle(tester, 4);
        expect(noConnectWords, findsNothing);
        expect(find.text('网络不好，未发送'), findsNothing, reason: '还在等');
        for (var i = 0; i < 7; i++) {
          await settle(tester, 8);
        }
        expect(find.text('网络不好，未发送'), findsOneWidget);
        expect(find.text('重试'), findsOneWidget);
        expect(sent, isEmpty);
        expect(text.text, '');
        expect(asr.isActive, isFalse);
        expect(capture.cancelled, isTrue, reason: '麦克风已经关了');
        // 重试：留着的录音（从按下起 3 块）重新识别
        await tester.tap(find.text('重试'));
        await settle(tester, 6);
        final peer = peers.single;
        expect(peer.got('stop'), isTrue);
        expectChunks(peer, 3);
        peer.finalText(0, '重试出来了。');
        peer.done('stop');
        await settle(tester);
        expect(text.text, '重试出来了。');
        expect(sent, isEmpty, reason: '重试的结果放进输入框，等用户确认再发');
        await finishUp(tester);
      },
    );

    testWidgets('0.2.6 按着的时候就连不上（飞行模式）：面板不收、麦克风照录到松手，松手后用完整录音给“重试”', (
      tester,
    ) async {
      await open(tester);
      var calls = 0;
      AipAsrSession.debugConnector = (url, headers) async {
        calls++;
        if (calls == 1) throw const SocketException('网络不通');
        final peer = _Peer();
        peers.add(peer);
        scheduleMicrotask(peer.ready);
        return peer.socket;
      };
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 3);
      // 连不上：面板还在，还是录音的样子，麦克风没关
      expect(panel, findsOneWidget);
      expect(find.text('松手 发送'), findsOneWidget);
      expect(noConnectWords, findsNothing);
      expect(find.text('网络不好，未发送'), findsNothing);
      expect(capture.cancelled, isFalse);
      capture.speak(2);
      await settle(tester, 2);
      expect(panel, findsOneWidget);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(panel, findsNothing);
      expect(find.text('网络不好，未发送'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(capture.cancelled, isTrue, reason: '松手后才关麦克风');
      expect(sent, isEmpty);
      await settle(tester, 4); // 提示条滑出来再点
      await tester.tap(find.text('重试'));
      await settle(tester, 6);
      final peer = peers.single;
      expect(peer.got('stop'), isTrue);
      expectChunks(peer, 4);
      peer.finalText(0, '找回来了。');
      peer.done('stop');
      await settle(tester);
      expect(text.text, '找回来了。');
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('0.2.6 按着的时候连不上，上滑取消：整段丢掉，不提示、不给重试', (tester) async {
      await open(tester);
      AipAsrSession.debugConnector = (url, headers) async {
        throw const SocketException('网络不通');
      };
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 3);
      expect(panel, findsOneWidget);
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await settle(tester, 3);
      expect(capture.cancelled, isTrue);
      expect(find.text('网络不好，未发送'), findsNothing);
      expect(find.text('重试'), findsNothing);
      expect(peers, isEmpty);
      await finishUp(tester);
    });

    testWidgets('0.2.6 按住时输入栏被移除（换页等）：麦克风照样关掉，不会漏麦', (tester) async {
      await open(tester);
      AipAsrSession.debugConnector = (url, headers) async {
        throw const SocketException('网络不通');
      };
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 3);
      expect(panel, findsOneWidget);
      expect(capture.open, 1, reason: '按着的时候麦克风开着');
      // 输入栏被销毁：多选临时移除、换页、路由替换等
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester, 3);
      expect(capture.open, 0, reason: '输入栏没了也要关麦');
      expect(capture.cancelled, isTrue);
      expect(capture.disposed, isTrue);
      await finger.cancel();
      await finishUp(tester);
    });

    testWidgets('0.2.6 重试进行中退到后台：重试停掉，不在后台继续上传', (tester) async {
      await open(tester);
      AipAsrSession.debugConnector = (url, headers) async {
        throw const SocketException('网络不通');
      };
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 3);
      capture.speak(2);
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(find.text('重试'), findsOneWidget);
      await settle(tester, 4); // 提示条滑出来再点
      // 点重试：这次连接挂住，重试一直在等
      final hung = <Completer<WebSocket>>[];
      AipAsrSession.debugConnector = (url, headers) {
        final c = Completer<WebSocket>();
        hung.add(c);
        return c.future;
      };
      await tester.tap(find.text('重试'));
      await settle(tester, 4);
      expect(hung, hasLength(1));
      // 退到后台
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await settle(tester, 2);
      // 连接后来才建立：重试已经取消，一连上就关掉，一块录音都不送
      final peer = _Peer();
      peers.add(peer);
      scheduleMicrotask(peer.ready);
      hung.single.complete(peer.socket);
      await settle(tester, 4);
      expect(peer.closedByApp, isTrue, reason: '重试取消后连上即关');
      expect(peer.frames, isEmpty, reason: '不在后台继续上传录音');
      expect(text.text, isEmpty);
      expect(find.text('已识别，确认后发送'), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      await finishUp(tester);
    });

    testWidgets('0.2.6 重试进行中点一下空输入框（想打字）：不会悄悄取消重试，识别结果照样进输入框', (
      tester,
    ) async {
      await open(tester);
      AipAsrSession.debugConnector = (url, headers) async {
        throw const SocketException('网络不通');
      };
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 3);
      capture.speak(2);
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(find.text('重试'), findsOneWidget);
      await settle(tester, 4);
      // 点重试：这次连接挂住，重试在等
      final hung = <Completer<WebSocket>>[];
      AipAsrSession.debugConnector = (url, headers) {
        final c = Completer<WebSocket>();
        hung.add(c);
        return c.future;
      };
      await tester.tap(find.text('重试'));
      await settle(tester, 4);
      expect(hung, hasLength(1));
      // 点一下空输入框想接着打字
      await tester.tap(holdLayer);
      await settle(tester, 3);
      // 连接建立：重试没有被取消，照常把录音送完，结果进输入框
      final peer = _Peer();
      peers.add(peer);
      scheduleMicrotask(peer.ready);
      hung.single.complete(peer.socket);
      await settle(tester, 6);
      expect(peer.closedByApp, isFalse, reason: '重试没有被取消');
      expect(peer.got('stop'), isTrue);
      expectChunks(peer, 4);
      peer.finalText(0, '打字的。');
      peer.done('stop');
      await settle(tester);
      expect(text.text, '打字的。');
      await finishUp(tester);
    });

    testWidgets('0.2.6 重试又失败：网络又断时还能再点“重试”；别的原因如实显示，录音也留着', (tester) async {
      await open(tester);
      final hung = <Completer<WebSocket>>[];
      hangFirstConnect(hung);
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 4);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      for (var i = 0; i < 7; i++) {
        await settle(tester, 8);
      }
      expect(find.text('网络不好，未发送'), findsOneWidget);
      // 第一次重试：中转说今天的时长用完了 → 如实显示，录音还在
      defaultConnector();
      onConnect = (p) => p.error('daily_quota');
      await tester.tap(find.text('重试'));
      await settle(tester, 6);
      expect(find.textContaining('今天的语音输入时长已经用完'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      // 第二次重试：网络又断了 → 还是“网络不好”，还能再试
      AipAsrSession.debugConnector = (url, headers) async {
        throw const SocketException('网络又不通');
      };
      await tester.tap(find.text('重试'));
      await settle(tester, 6);
      expect(find.text('网络不好，未发送'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      // 第三次重试：通了
      onConnect = (p) => p.ready();
      AipAsrSession.debugConnector = (url, headers) async {
        final peer = _Peer();
        peers.add(peer);
        scheduleMicrotask(peer.ready);
        return peer.socket;
      };
      await tester.tap(find.text('重试'));
      await settle(tester, 6);
      final peer = peers.last;
      expectChunks(peer, 2);
      peer.finalText(0, '第三次。');
      peer.done('stop');
      await settle(tester);
      expect(text.text, '第三次。');
      expect(find.text('已识别，确认后发送'), findsOneWidget);
      await finishUp(tester);
    });

    testWidgets('0.2.6 重试进行中又开始按住说话：重试被取消（不抢密钥），新的按住照常', (tester) async {
      await open(tester);
      final hung = <Completer<WebSocket>>[];
      hangFirstConnect(hung);
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(2);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 4);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      for (var i = 0; i < 7; i++) {
        await settle(tester, 8);
      }
      expect(find.text('重试'), findsOneWidget);
      // 点重试：这次连接挂住，重试一直在等
      AipAsrSession.debugConnector = (url, headers) {
        final c = Completer<WebSocket>();
        hung.add(c);
        return c.future;
      };
      await tester.tap(find.text('重试'));
      await settle(tester, 4);
      expect(hung, hasLength(2));
      // 马上按住说下一句
      onConnect = (p) => p.ready();
      defaultConnector();
      final second = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 20));
      capture.speak(1);
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 4);
      final peer = peers.single;
      peer.ready();
      await settle(tester, 4);
      expect(asr.isListening, isTrue);
      expect(panel, findsOneWidget);
      await holdLongEnough(tester, second);
      await settle(tester, 4);
      expect(peer.got('stop'), isTrue);
      peer.finalText(0, '下一句。');
      peer.done('stop');
      await settle(tester);
      expect(sent.map((s) => s.text), ['下一句。']);
      expect(text.text, isEmpty, reason: '发出去了，输入框清空');
      await finishUp(tester);
    });

    testWidgets('0.2.6 快速连按两下麦克风：第一路的麦克风先关好，第二路才开，不会两路同时录', (tester) async {
      await open(tester, wide: true);
      // 第一路关得慢一点：还没关好就马上又按下麦克风
      capture.cancelDelay = const Duration(milliseconds: 50);
      final first = await tester.startGesture(tester.getCenter(mic));
      await tester.pump(const Duration(milliseconds: 30));
      expect(capture.starts, 1, reason: '按下就开始提前录');
      await first.up();
      final second = await tester.startGesture(tester.getCenter(mic));
      await tester.pump(const Duration(milliseconds: 80));
      await settle(tester, 2);
      expect(capture.events.take(3), ['start', 'cancel', 'start'], reason: '先关好第一路，才开第二路');
      expect(capture.maxOpen, 1, reason: '任何时候都只有一路在录');
      expect(capture.starts, 2, reason: '提前录的一路 + 点麦克风这次开的一路，没有第三路');
      await second.up();
      await settle(tester, 2);
      expect(capture.starts, 2, reason: '第二下松开不会再开一路');
      unawaited(asr.cancel());
      await settle(tester, 3);
      expect(capture.open, 0, reason: '都关好了');
      await finishUp(tester);
    });

    testWidgets('0.2.5 最后没有文字：提示没识别到、这次没发，并带“重试”', (tester) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      capture.speak(2);
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      peer.done('stop');
      await settle(tester);
      expect(find.text('没有识别到内容，这次没有发送'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('0.2.5 第一次按住（按下时还没权限、按住时才授权）：授权后也是先开始录再连，连上前说的不丢', (
      tester,
    ) async {
      await open(tester);
      var asked = 0;
      debugAipMicrophonePermission = () async =>
          ++asked == 1 ? PermissionStatus.denied : PermissionStatus.granted;
      onConnect = (_) {};
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 100));
      expect(capture.started, isFalse, reason: '按下时还没权限，不提前录');
      await tester.pump(const Duration(milliseconds: 240));
      await tester.pump(const Duration(milliseconds: 20));
      expect(asked, 2);
      expect(capture.started, isTrue, reason: '授权后马上开始录，不等连上');
      expect(asr.isListening, isFalse);
      expect(find.text('松手 发送'), findsOneWidget);
      capture.speak(2);
      await settle(tester, 3);
      final peer = peers.single;
      peer.ready();
      await settle(tester, 3);
      capture.speak(1);
      peer.partial(0, '第一次');
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expectChunks(peer, 3);
      peer.finalText(0, '第一次。');
      peer.done('stop');
      await settle(tester);
      expect(sent.map((s) => s.text), ['第一次。']);
      await finishUp(tester);
    });

    testWidgets('0.2.5 还没给过录音权限：按下不提前录（第一次按住时照旧先问权限）', (tester) async {
      await open(tester);
      debugAipMicrophonePermission = () async => PermissionStatus.denied;
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 100));
      expect(capture.started, isFalse);
      await finger.up();
      await settle(tester, 2);
      expect(capture.started, isFalse);
      expect(peers, isEmpty);
      await finishUp(tester);
    });

    testWidgets('输入框有文字 / 正在打字时：没有按住说话这一层，长按照旧（选字、粘贴）', (tester) async {
      await open(tester, initial: '已经写了一半');
      expect(holdLayer, findsNothing);
      await tester.longPress(find.byType(EditableText).first);
      await settle(tester, 2);
      expect(asr.isActive, isFalse);
      expect(panel, findsNothing);
      // 长按把输入框点进去了（在打字）；用键盘把字删光（onChanged 触发重建）
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      // 0.2.12：输入框空着时，就算还聚焦着（键盘开着）也保留按住说话这一层——
      // 长按照样进入按住说话并收起键盘；点一下照常是打字
      expect(holdLayer, findsOneWidget);
      // 收起键盘（不在打字）、输入框是空的：照样可以按住说话
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      expect(holdLayer, findsOneWidget);
      // 点一下 = 进入打字（键盘弹出来），输入框还是空的，层留着；长按才是按住说话
      await tester.tap(holdLayer);
      await tester.pump();
      expect(holdLayer, findsOneWidget);
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    // ---------------------------------------------------------------- 0.2.12 键盘 / 焦点

    testWidgets('0.2.12 键盘弹出（聚焦）后长按输入区：进入按住说话并立刻收起键盘；松手发送后键盘保持收起', (
      tester,
    ) async {
      await asPhone(() async {
        await open(tester);
        // 点输入区：聚焦打字，键盘弹出来
        await tester.tap(holdLayer);
        await tester.pump();
        final focus = FocusManager.instance.primaryFocus!;
        expect(focus.hasFocus, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
        // 输入框空着：按住说话这一层还在（0.2.12 之前聚焦就拆层，长按落到选字 / 粘贴上）
        expect(holdLayer, findsOneWidget);
        // 键盘占着 300dp：浮层底部弧带 / 胶囊抬到键盘上方（360×780 → 顶边 780-198-300=282）
        tester.view.viewInsets = const FakeViewPadding(bottom: 900);
        addTearDown(tester.view.resetViewInsets);
        await tester.pump();
        final finger = await tester.startGesture(tester.getCenter(holdLayer));
        await tester.pump(const Duration(milliseconds: 320));
        await settle(tester);
        expect(asr.isListening, isTrue);
        expect(panel, findsOneWidget);
        // 进入按住说话：焦点拿掉、输入法明确收起
        expect(focus.hasFocus, isFalse);
        expect(tester.testTextInput.isVisible, isFalse);
        // 键盘还没收完（inset 还在）：胶囊和命中区都在键盘上方，没有被挡住
        // （0.2.12 弧形胶囊，评审后：360×780 上「取消」文字中心 (61.05, 656.44)，抬 300 → y 356.44）
        expect(tester.getCenter(cancelTarget).dx, closeTo(61.05, .02));
        expect(tester.getCenter(cancelTarget).dy, closeTo(356.44, .02));
        expect(tester.getCenter(toTextTarget).dy, closeTo(356.44, .02));
        // 整块底部弧形区域（白色大圆 + 弧形胶囊）也一起抬到键盘上方：底边 = 780 - 300
        expect(tester.getRect(dome).bottom, closeTo(480, .01));
        // 键盘收掉了：落回屏幕底部
        tester.view.resetViewInsets();
        await tester.pump();
        expect(tester.getCenter(cancelTarget).dy, closeTo(656.44, .02));
        expect(tester.getCenter(toTextTarget).dy, closeTo(656.44, .02));
        expect(tester.getRect(dome).bottom, closeTo(780, .01));
        final peer = peers.last;
        await tester.pump(const Duration(milliseconds: 720));
        peer.partial(0, '键盘开着也能说');
        await settle(tester, 4);
        expect(panelText(tester), '键盘开着也能说');
        await holdLongEnough(tester, finger);
        await settle(tester, 4);
        expect(panelStatus(tester), '正在发送…');
        peer.finalText(0, '键盘开着也能说。');
        peer.done('stop');
        await settle(tester);
        expect(sent.map((s) => s.text), ['键盘开着也能说。']);
        expect(panelStatus(tester), '已发送');
        // 松手发送后不会把焦点要回来：键盘保持收起
        expect(focus.hasFocus, isFalse);
        expect(tester.testTextInput.isVisible, isFalse);
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();
        expect(panel, findsNothing);
        expect(holdLayer, findsOneWidget);
        await finishUp(tester);
      });
    });

    testWidgets('0.2.12 键盘弹出后长按 → 滑到「取消」松手：键盘保持收起，不发送', (tester) async {
      await asPhone(() async {
        await open(tester);
        await tester.tap(holdLayer);
        await tester.pump();
        final focus = FocusManager.instance.primaryFocus!;
        expect(focus.hasFocus, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
        final finger = await tester.startGesture(tester.getCenter(holdLayer));
        await tester.pump(const Duration(milliseconds: 320));
        await settle(tester);
        expect(panel, findsOneWidget);
        expect(focus.hasFocus, isFalse);
        final peer = peers.last;
        await tester.pump(const Duration(milliseconds: 720));
        peer.partial(0, '不要了');
        await settle(tester, 2);
        await moveToTarget(tester, finger, cancelTarget);
        expect(find.text('松手 取消'), findsNWidgets(2));
        await holdLongEnough(tester, finger);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 30));
        expect(
          find.byKey(const ValueKey('aip-hold-shatter')),
          findsOneWidget,
          reason: '取消松手照常播文字碎裂',
        );
        await tester.pump(const Duration(milliseconds: 450));
        await tester.pump();
        await tester.runAsync(() async {});
        await tester.pump();
        expect(panel, findsNothing);
        expect(sent, isEmpty);
        expect(text.text, '');
        expect(focus.hasFocus, isFalse, reason: '取消后不会把焦点要回来');
        expect(tester.testTextInput.isVisible, isFalse);
        expect(asr.isActive, isFalse);
        await finishUp(tester);
      });
    });

    testWidgets('0.2.12 键盘弹出后长按 → 滑到「编辑」松手：文字留在输入框、焦点回到输入框继续改', (
      tester,
    ) async {
      await asPhone(() async {
        await open(tester);
        await tester.tap(holdLayer);
        await tester.pump();
        final focus = FocusManager.instance.primaryFocus!;
        expect(focus.hasFocus, isTrue);
        final finger = await tester.startGesture(tester.getCenter(holdLayer));
        await tester.pump(const Duration(milliseconds: 320));
        await settle(tester);
        expect(focus.hasFocus, isFalse);
        final peer = peers.last;
        await tester.pump(const Duration(milliseconds: 720));
        peer.partial(0, '先记下来');
        await settle(tester, 2);
        await moveToTarget(tester, finger, toTextTarget);
        await holdLongEnough(tester, finger);
        await settle(tester, 4);
        peer.finalText(0, '先记下来。');
        peer.done('stop');
        await settle(tester);
        expect(panelStatus(tester), '已转成文字');
        expect(sent, isEmpty);
        expect(text.text, '先记下来。');
        // 只有「编辑」才把焦点要回来（键盘弹出来继续改字）
        expect(focus.hasFocus, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
        await finishUp(tester);
      });
    });

    testWidgets('0.2.12 键盘还占着时：底部弧带 / 胶囊抬到键盘上方，命中区跟着抬（旧位置不算）', (
      tester,
    ) async {
      await asPhone(() async {
        await open(tester);
        await tester.tap(holdLayer);
        await tester.pump();
        tester.view.viewInsets = const FakeViewPadding(bottom: 900);
        addTearDown(tester.view.resetViewInsets);
        await tester.pump();
        final finger = await tester.startGesture(tester.getCenter(holdLayer));
        await tester.pump(const Duration(milliseconds: 320));
        await settle(tester);
        expect(panel, findsOneWidget);
        // 键盘 300dp 还占着：胶囊文字中心抬到 780-300-118+196.29-234.29·cos(30.52°) ≈ 356.44
        final lifted = tester.getCenter(cancelTarget);
        expect(lifted.dy, closeTo(356.44, .02));
        expect(tester.getCenter(toTextTarget).dy, closeTo(356.44, .02));
        // 抬上去之后的位置算「取消」
        await finger.moveTo(lifted);
        await tester.pump();
        expect(tester.widget<Text>(panelLabel).data, '松手 取消');
        // 原来（没抬）的位置不算：键盘挡着的地方不是命中区
        await finger.moveTo(Offset(lifted.dx, 656.44));
        await tester.pump();
        expect(tester.widget<Text>(panelLabel).data, '松手 发送');
        // 移回抬上去的位置，按住够久再松手 = 取消，不发送
        await finger.moveTo(lifted);
        await tester.pump();
        expect(tester.widget<Text>(panelLabel).data, '松手 取消');
        await holdLongEnough(tester, finger);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await settle(tester, 2);
        expect(panel, findsNothing);
        expect(sent, isEmpty);
        await finishUp(tester);
      });
    });

    testWidgets('按住麦克风和按住输入框是同一条路：松手发送、上滑取消', (tester) async {
      await open(tester, wide: true);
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
          await moveToTarget(tester, finger, cancelTarget);
          expect(panelLabel, findsOneWidget);
          expect(tester.widget<Text>(panelLabel).data, '松手 取消');
          expect(find.text('松手 取消'), findsNWidgets(2));
        }
        await holdLongEnough(tester, finger);
        await settle(tester, 4); // 松手后多录 250 毫秒（尾音）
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
      await open(tester, wide: true);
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

    testWidgets('0.2.11 读屏打开时：两行布局（平板 / 桌面）不加按住说话这一层，用麦克风按钮', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await open(tester, wide: true);
      expect(holdLayer, findsNothing);
      expect(mic, findsOneWidget);
      await finishUp(tester);
    });

    testWidgets('0.2.11 读屏打开时：手机胶囊没有麦克风，按住说话层照样保留（长按输入区可用）', (
      tester,
    ) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await asPhone(() async {
        await open(tester);
        expect(find.byKey(const ValueKey('aip-voice-mic')), findsNothing);
        expect(mic, findsNothing);
        expect(holdLayer, findsOneWidget);
        await finishUp(tester);
      });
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
      await open(tester, initial: '帮我看一下：', wide: true);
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
      await open(tester, initial: '原来的字', wide: true);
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
      await open(tester, initial: '原来的字', wide: true);
      await tester.tap(mic);
      await settle(tester);
      expect(find.textContaining('充值或续费'), findsOneWidget);
      // 我们自己的说明原样显示：不套“语音识别失败：”的壳，也不是服务端的原文
      expect(find.textContaining('语音识别失败'), findsNothing);
      expect(find.textContaining('服务端原文'), findsNothing);
      expect(recording, findsNothing);
      // 按下麦克风时提前开的那路录音（0.2.5）已经关掉，一个字节都没发
      expect(capture.cancelled, isTrue);
      expect(peers.last.frames, isEmpty);
      expect(text.text, '原来的字');
      expect(mic, findsOneWidget, reason: '余额不足不会把麦克风按钮收起来');
      await finishUp(tester);
    });

    testWidgets('说到一半出错：退出录音，已经识别的文字留在输入框，提示再试', (tester) async {
      await open(tester, wide: true);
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
      await open(tester, wide: true);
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
      await open(tester, initial: '原来的字', wide: true);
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
      await open(tester, claudeKey: false, wide: true);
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
      await open(tester, wide: true);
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
      await open(tester, wide: true);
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
      await open(tester, wide: true);
      await tester.tap(mic);
      await settle(tester);
      expect(find.textContaining('暂时关闭'), findsOneWidget);
      await finishUp(tester);
      expect(mic, findsOneWidget);
    });

    testWidgets('蓝牙耳机麦克风的提示：正在录音的输入栏显示，录音不停；没在录音时不显示', (tester) async {
      await open(tester, wide: true);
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
      await open(tester, wide: true);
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

    // ---------------------------------------------------------------- 0.2.9 独立评审验收

    /// 10ms 一步推进假时钟（每步先让出真事件循环，和 [settle] 一样），直到 [cond] 成立或超时。
    Future<int> stepUntil(
      WidgetTester tester,
      bool Function() cond, {
      int maxMs = 3000,
      int stepMs = 10,
    }) async {
      var ms = 0;
      while (ms < maxMs && !cond()) {
        await tester.runAsync(() async {});
        await tester.pump(Duration(milliseconds: stepMs));
        ms += stepMs;
      }
      return ms;
    }

    testWidgets('评审验收 1+7：5 个按下点 + 麦克风，取消 / 转文字 / 面板 / 提示的位置逐像素一致；连续 3 次一样', (
      tester,
    ) async {
      // 0.2.11：麦克风按钮只在两行布局里，这里用宽屏；目标位置只跟屏幕大小有关，照样固定。
      await open(tester, wide: true);
      final layer = tester.getRect(holdLayer);
      final points = <Offset>[
        Offset(layer.left + 10, layer.center.dy),
        layer.center,
        Offset(layer.right - 10, layer.center.dy),
        Offset(layer.left + 10, layer.top + 6),
        Offset(layer.right - 10, layer.bottom - 6),
      ];
      List<Rect> snap() => [
        tester.getRect(cancelTarget),
        tester.getRect(toTextTarget),
        tester.getRect(panel),
        tester.getRect(panelLabel),
      ];
      List<Rect>? first;
      Future<void> record(List<Rect> rects, String where) async {
        if (first == null) {
          first = rects;
          return;
        }
        for (var i = 0; i < rects.length; i++) {
          expect(rects[i], first![i], reason: '$where 第 $i 个位置和第一次不一样');
        }
      }

      for (var i = 0; i < points.length; i++) {
        final finger = await tester.startGesture(points[i]);
        await tester.pump(const Duration(milliseconds: 320));
        await settle(tester);
        expect(panel, findsOneWidget, reason: '按下点 $i 没进按住说话');
        await record(snap(), '按下点 $i');
        await moveToTarget(tester, finger, cancelTarget);
        await holdLongEnough(tester, finger);
        await settle(tester);
        await finishUp(tester);
      }
      // 麦克风按住
      final micFinger = await tester.startGesture(tester.getCenter(mic));
      await tester.pump(const Duration(milliseconds: 650));
      await settle(tester);
      expect(panel, findsOneWidget);
      await record(snap(), '麦克风');
      await moveToTarget(tester, micFinger, cancelTarget);
      await holdLongEnough(tester, micFinger);
      await settle(tester);
      await finishUp(tester);
      // 连续 3 次按住-取消，位置完全一致
      for (var i = 0; i < 3; i++) {
        final finger = await tester.startGesture(layer.center);
        await tester.pump(const Duration(milliseconds: 320));
        await settle(tester);
        await record(snap(), '第 ${i + 1} 次重复');
        await moveToTarget(tester, finger, cancelTarget);
        await holdLongEnough(tester, finger);
        await settle(tester);
        await finishUp(tester);
      }
      // 固定位置本身：两个目标在屏幕正中附近、左右并排，和手指按下的位置无关
      final fixed = first!;
      final cancelRect = fixed[0];
      final toTextRect = fixed[1];
      expect(cancelRect.top, closeTo(toTextRect.top, 0.01));
      // 0.2.11 微信式：左「取消」胶囊在屏幕左侧、右「编辑」胶囊在右侧，左右对称（宽屏两行布局时屏幕宽 1200dp）
      final screenW =
          tester.view.physicalSize.width / tester.view.devicePixelRatio;
      expect(cancelRect.center.dx, lessThan(screenW / 2));
      expect(toTextRect.center.dx, greaterThan(screenW / 2));
      expect(
        screenW - toTextRect.center.dx,
        closeTo(cancelRect.center.dx, 0.01),
        reason: '左右两枚胶囊按钮对称',
      );
    });

    testWidgets('评审验收 2：命中区就是画出来的弧形胶囊（胶囊上 = 选中；胶囊外 16px / 两枚之间的中缝 / 靠大圆一侧都不选中），和按下点无关', (
      tester,
    ) async {
      await open(tester);
      final layer = tester.getRect(holdLayer);
      // 故意按在左上角，不是正中
      final finger = await tester.startGesture(
        Offset(layer.left + 12, layer.top + 10),
      );
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester);
      String label() => tester.widget<Text>(panelLabel).data!;
      final cr = tester.getRect(cancelTarget);
      final tr = tester.getRect(toTextTarget);
      Future<void> at(Offset p) async {
        await finger.moveTo(p);
        await tester.pump();
      }

      await at(cr.center);
      expect(label(), '松手 取消');
      // 0.2.12 弧形胶囊：命中区按胶囊形状算——离文字中心 36dp（文字锚点框外、胶囊厚度以内）照样算「取消」
      await at(cr.center + const Offset(0, 36));
      expect(label(), '松手 取消');
      await at(cr.center + const Offset(0, -36));
      expect(label(), '松手 取消');
      // 取消锚点框下边再往外 16px（靠白色大圆一侧）：不算取消
      await at(cr.center + Offset(0, cr.height / 2 + 16));
      expect(label(), '松手 发送');
      // 取消锚点框上边再往外 16px（胶囊外沿以外）：不算取消
      await at(cr.center + Offset(0, -(cr.height / 2 + 16)));
      expect(label(), '松手 发送');
      // 两枚胶囊之间的中缝正中：不算任何一边
      await at(Offset((cr.right + tr.left) / 2, cr.center.dy));
      expect(label(), '松手 发送');
      await at(tr.center);
      expect(label(), '松手 编辑');
      // 编辑锚点框上边再往外 16px（胶囊外沿以外）：不算编辑
      await at(tr.center + Offset(0, -(tr.height / 2 + 16)));
      expect(label(), '松手 发送');
      // 两枚内圆头之间、比胶囊外沿再高 16px（中缝正上方，屏幕正中）：不算任何一边
      await at(Offset(tr.center.dx - tr.width / 2 - 43, tr.center.dy - tr.height / 2 - 11));
      expect(label(), '松手 发送');
      // 回到取消胶囊上松手：取消
      await at(cr.center);
      expect(label(), '松手 取消');
      await holdLongEnough(tester, finger);
      await settle(tester);
      expect(sent, isEmpty);
      expect(capture.cancelled, isTrue);
      await finishUp(tester);
    });

    testWidgets('评审验收 3：松手第 1 帧“正在发送…”，识别即时完成时气泡 ≤400ms；“已发送”可见 500–700ms，淡出 150–200ms，面板总残留 ≤1.4s', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '好');
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      // 松手后的第一帧
      await tester.pump();
      expect(panelStatus(tester), '正在发送…');
      final status = find.byKey(const ValueKey('aip-hold-status'));
      var elapsed = 0;
      var replied = false;
      var sentAt = -1;
      var doneAt = -1;
      var goneAt = -1;
      while (elapsed < 2000) {
        await tester.runAsync(() async {});
        await tester.pump(const Duration(milliseconds: 10));
        elapsed += 10;
        if (!replied && peer.got('stop')) {
          replied = true;
          // 识别即时完成
          peer.finalText(0, '好。');
          peer.done('stop');
        }
        if (sent.isNotEmpty && sentAt < 0) sentAt = elapsed;
        if (sentAt >= 0 &&
            doneAt < 0 &&
            status.evaluate().isNotEmpty &&
            tester.widget<Text>(status).data == '已发送') {
          doneAt = elapsed;
        }
        if (doneAt >= 0 && panel.evaluate().isEmpty) {
          goneAt = elapsed;
          break;
        }
      }
      expect(sentAt, inInclusiveRange(1, 400), reason: '松手到发出（气泡）要 ≤400ms');
      expect(doneAt, greaterThanOrEqualTo(sentAt));
      expect(doneAt - sentAt, lessThanOrEqualTo(60), reason: '发出去后马上显示“已发送”');
      // “已发送”停 650ms，再淡出 180ms
      expect(goneAt - doneAt, inInclusiveRange(780, 900));
      expect(goneAt, lessThanOrEqualTo(1400), reason: '面板总残留 ≤1.4s');
      expect(sent.map((s) => s.text), ['好。']);
      await finishUp(tester);
    });

    testWidgets('评审验收 4：取消：松手后 ≤100ms 面板消失、无 Toast、无消息、只有一次取消触感', (
      tester,
    ) async {
      final haptics = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'HapticFeedback.vibrate') {
            haptics.add('${call.arguments}');
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      await moveToTarget(tester, finger, cancelTarget);
      await tester.pump();
      haptics.clear();
      await finger.up();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(panel, findsNothing, reason: '取消松手后 ≤100ms 面板消失');
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 1500));
      expect(find.byKey(const ValueKey('aip-hold-toast')), findsNothing);
      expect(sent, isEmpty);
      expect(peer.got('stop'), isFalse);
      expect(
        haptics.where((h) => h.contains('selectionClick')).length,
        1,
        reason: '取消触感一次',
      );
      await finishUp(tester);
    });

    testWidgets('评审验收 5：0.9s 松手 → 居中 Toast 可见 1.0–1.4s 且不发；1.1s 松手 → 发送；轻点 <300ms → 不录音', (
      tester,
    ) async {
      await open(tester);
      final toast = find.byKey(const ValueKey('aip-hold-toast'));
      final size = tester.view.physicalSize / tester.view.devicePixelRatio;
      // 0.9 秒松手
      var finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 2); // 约 0.48 秒
      await tester.pump(const Duration(milliseconds: 420)); // 约 0.90 秒
      await finger.up();
      var elapsed = 0;
      var toastAt = -1;
      var toastGoneAt = -1;
      var panelGoneAt = -1;
      while (elapsed < 2500) {
        await tester.runAsync(() async {});
        await tester.pump(const Duration(milliseconds: 10));
        elapsed += 10;
        if (panelGoneAt < 0 && panel.evaluate().isEmpty) panelGoneAt = elapsed;
        if (toastAt < 0 && toast.evaluate().isNotEmpty) {
          toastAt = elapsed;
          expect(panel, findsNothing, reason: '太短时面板先收起再出 Toast（不同时存在）');
          final c = tester.getCenter(toast);
          expect((c.dx - size.width / 2).abs(), lessThan(2), reason: '居中（不是底部）');
          expect((c.dy - size.height / 2).abs(), lessThan(2), reason: '居中（不是底部）');
        }
        if (toastAt >= 0 && toastGoneAt < 0 && toast.evaluate().isEmpty) {
          toastGoneAt = elapsed;
          break;
        }
      }
      expect(toastAt, inInclusiveRange(1, 120));
      expect(panelGoneAt, lessThanOrEqualTo(toastAt), reason: '面板先收，再出 Toast');
      expect(toastGoneAt - toastAt, inInclusiveRange(1000, 1400));
      expect(sent, isEmpty);
      expect(capture.cancelled, isTrue, reason: '提前录的也丢掉');
      await finishUp(tester);

      // 1.1 秒松手：照常发送
      finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 2); // 约 0.48 秒
      await tester.pump(const Duration(milliseconds: 620)); // 约 1.10 秒
      await finger.up();
      final peer = peers.last;
      await stepUntil(tester, () => peer.got('stop'));
      peer.finalText(0, '好。');
      peer.done('stop');
      await stepUntil(tester, () => sent.isNotEmpty);
      expect(sent.map((s) => s.text), ['好。']);
      expect(find.text('说话时间太短'), findsNothing);
      await finishUp(tester);

      // 轻点 <300ms：不录音、不发送（按住层还在就点它，不在就点输入框）
      await tester.tap(
        holdLayer.evaluate().isNotEmpty
            ? holdLayer
            : find.byType(EditableText).first,
      );
      await settle(tester);
      expect(asr.isActive, isFalse);
      expect(sent, hasLength(1));
      await finishUp(tester);
    });

    testWidgets('评审验收 6：麦克风按住 350ms 松手 → “说话时间太短”，不进点按模式；轻点 → 点按模式（阈值 300ms）', (
      tester,
    ) async {
      await open(tester, wide: true);
      // 按住 350ms（过了 300ms 长按阈值、不到 1 秒）
      var finger = await tester.startGesture(tester.getCenter(mic));
      await tester.pump(const Duration(milliseconds: 350));
      await settle(tester, 2);
      await finger.up();
      await settle(tester, 4);
      expect(find.text('说话时间太短'), findsOneWidget);
      expect(recording, findsNothing, reason: '不进点按模式');
      expect(asr.isActive, isFalse);
      expect(sent, isEmpty);
      await finishUp(tester);
      // 轻点（<300ms）：点按模式，开始常驻录音
      finger = await tester.startGesture(tester.getCenter(mic));
      await tester.pump(const Duration(milliseconds: 200));
      await finger.up();
      await settle(tester);
      expect(recording, findsOneWidget);
      expect(asr.isListening, isTrue);
      await tester.tap(cancel);
      await settle(tester);
      await finishUp(tester);
    });

    testWidgets('评审验收 8：320dp 窄屏按住说话，底栏不溢出、不重复波形，只有一句短提示', (tester) async {
      await open(tester);
      tester.view.physicalSize = const Size(960, 2340); // 320dp 宽
      await tester.pump();
      expect(tester.takeException(), isNull);
      final (finger, peer) = await holdInput(tester);
      expect(tester.takeException(), isNull);
      final row = find.byKey(const ValueKey('aip-voice-hold'));
      expect(row, findsOneWidget);
      final hint = find.descendant(of: row, matching: find.byType(Text));
      expect(hint, findsOneWidget);
      final t = tester.widget<Text>(hint);
      expect(t.data, '松手 发送 · 上滑 取消');
      expect(t.maxLines, 1);
      expect(t.overflow, TextOverflow.ellipsis);
      expect(find.text('松手 发送'), findsOneWidget, reason: '面板里那句，不是底栏');
      await moveToTarget(tester, finger, cancelTarget);
      expect(tester.takeException(), isNull);
      await holdLongEnough(tester, finger);
      await settle(tester);
      expect(peer.got('stop'), isFalse);
      await finishUp(tester);
    });

    testWidgets('评审验收 10：录音中显示时长，最后 10 秒倒计时，到上限自动按松手发送（同样的“正在发送… / 已发送”过渡）', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester); // 按下后约 1.5 秒
      final duration = find.byKey(const ValueKey('aip-hold-duration'));
      final countdown = find.byKey(const ValueKey('aip-hold-countdown'));
      String durationText() => tester.widget<Text>(duration).data!;
      expect(durationText(), '00:01');
      expect(countdown, findsNothing);

      await tester.pump(const Duration(seconds: 48)); // 约 49.5 秒
      expect(durationText(), '00:49');
      expect(countdown, findsNothing);
      await tester.pump(const Duration(seconds: 1)); // 约 50.5 秒
      expect(durationText(), '00:50');
      expect(tester.widget<Text>(countdown).data, '还可以说 10 秒');

      // 继续到 59 秒：自动按松手发送（手指还按着也算）
      var waited = 0;
      while (waited < 10000 &&
          find.byKey(const ValueKey('aip-hold-status')).evaluate().isEmpty) {
        await tester.runAsync(() async {});
        await tester.pump(const Duration(milliseconds: 100));
        waited += 100;
      }
      expect(panelStatus(tester), '正在发送…', reason: '到上限自动进入发送过渡');
      await tester.pump(const Duration(milliseconds: 300));
      expect(duration, findsNothing, reason: '录音内容（时长 / 倒计时）换成了发送过渡');
      await stepUntil(tester, () => peer.got('stop'));
      peer.finalText(0, '说到上限了。');
      peer.done('stop');
      await stepUntil(
        tester,
        () =>
            find.byKey(const ValueKey('aip-hold-status')).evaluate().isNotEmpty &&
            tester
                    .widget<Text>(
                      find.byKey(const ValueKey('aip-hold-status')),
                    )
                    .data ==
                '已发送',
      );
      expect(sent.map((s) => s.text), ['说到上限了。']);
      // 之后手指抬起：不再发第二次
      await finger.up();
      await settle(tester);
      expect(sent, hasLength(1));
      await finishUp(tester);
      expect(panel, findsNothing);
    });

    // ---------------------------------------------------------------- 0.2.10 手机单行胶囊

    testWidgets('0.2.11 手机单行胶囊：占位“发消息或按住说话…”，+ 在左，发送键在右，发送箭头左边不再有麦克风；没有第二行的模型 / 强度按钮', (
      tester,
    ) async {
      await asPhone(() async {
        await open(tester);
        // 第一次还是那句引导；看过一次之后换成胶囊的占位
        expect(find.text('按住 说话，松开 发送，上滑 取消'), findsOneWidget);
        await tester.runAsync(() => settings.markAipHoldTalkHintSeen());
        await tester.pump();
        final placeholder = find.text('发消息或按住说话…');
        expect(placeholder, findsOneWidget);

        final add = find.byKey(const ValueKey('aip-capsule-add'));
        expect(add, findsOneWidget);
        final send = find.byKey(const ValueKey('send'));
        expect(send, findsOneWidget);
        // 0.2.11：发送箭头左边的麦克风删掉了（点按语音在手机上不再有入口；长按输入区仍能按住说话）
        expect(find.byKey(const ValueKey('aip-voice-mic')), findsNothing);
        expect(mic, findsNothing);
        // 一整行：+ 在左，输入在中间，发送在右
        expect(
          tester.getCenter(add).dx,
          lessThan(tester.getCenter(placeholder).dx),
        );
        expect(
          tester.getCenter(send).dx,
          greaterThan(tester.getCenter(placeholder).dx),
        );
        // + 和发送在同一行（没有第二行工具条）
        expect(
          (tester.getCenter(add).dy - tester.getCenter(send).dy).abs(),
          lessThan(4),
        );
        // 模型 / 推理强度按钮从输入栏拿掉了（挪到顶部标题栏）
        expect(find.byTooltip('选择模型'), findsNothing);
        expect(find.byTooltip('思维链强度'), findsNothing);
        await finishUp(tester);
      });
    });

    testWidgets('0.2.10 手机单行胶囊：点 + 打开更多；按住胶囊输入区 300ms 进入按住说话，松手发送', (
      tester,
    ) async {
      await asPhone(() async {
        var more = 0;
        await open(tester, onMore: () => more++);
        await tester.tap(find.byKey(const ValueKey('aip-capsule-add')));
        await tester.pump();
        expect(more, 1);
        expect(asr.isActive, isFalse);
        expect(panel, findsNothing);
        // 按住胶囊中间（输入区）照样进入按住说话
        final (finger, peer) = await holdInput(tester);
        capture.speak(5);
        peer.partial(0, '胶囊里按住');
        await settle(tester, 4);
        expect(panelText(tester), '胶囊里按住');
        await holdLongEnough(tester, finger);
        await settle(tester, 4);
        expect(panelStatus(tester), '正在发送…');
        peer.finalText(0, '胶囊里按住。');
        peer.done('stop');
        await settle(tester);
        expect(sent.map((s) => s.text), ['胶囊里按住。']);
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();
        expect(panel, findsNothing);
        await finishUp(tester);
      });
    });

    testWidgets('0.2.11 手机单行胶囊：没有麦克风按钮；点输入区还是聚焦打字，不会开始录音；宽屏两行布局麦克风照旧', (
      tester,
    ) async {
      await asPhone(() async {
        await open(tester);
        expect(find.byKey(const ValueKey('aip-voice-mic')), findsNothing);
        expect(mic, findsNothing);
        // 点胶囊输入区：聚焦（键盘弹出来），不是开始录音
        await tester.tap(find.byType(TextField));
        await tester.pump();
        expect(asr.isActive, isFalse);
        expect(recording, findsNothing);
        expect(panel, findsNothing);
        expect(text.text, isEmpty);
        await finishUp(tester);
      });
      // 平板 / 桌面两行布局（宽屏）：麦克风还在，点一下进入点按录音（不受手机胶囊改动影响）
      await open(tester, wide: true);
      expect(find.byKey(const ValueKey('aip-voice-mic')), findsOneWidget);
      expect(mic, findsOneWidget);
      await tester.tap(mic);
      await settle(tester);
      expect(asr.isListening, isTrue);
      expect(recording, findsOneWidget);
      await tester.tap(cancel);
      await settle(tester);
      await finishUp(tester);
    });

    testWidgets('0.2.10 手机单行胶囊：生成中空输入时右边是停止；有字时变回发送箭头，点了照常发出', (
      tester,
    ) async {
      await asPhone(() async {
        var stopped = 0;
        await open(tester, loading: true, onStop: () => stopped++);
        expect(find.byKey(const ValueKey('stop')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('stop')));
        await tester.pump();
        expect(stopped, 1);
        // 生成中也能按住说话
        expect(holdLayer, findsOneWidget);
        await tester.enterText(find.byType(TextField), '生成中接着说');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byKey(const ValueKey('send')), findsOneWidget);
        expect(find.byKey(const ValueKey('stop')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('send')));
        await tester.pump();
        expect(sent.map((s) => s.text), ['生成中接着说']);
        await finishUp(tester);
      });
    });

    // ---------------------------------------------------------------- 0.2.11 / 0.2.12 语音 UI 改版

    /// 气泡表面的最终底色：取气泡子树里最内层带颜色的 DecoratedBox
    /// （buildChatSentBubble：默认样式就是 buildSharedChatSurface 的 DecoratedBox，颜色是
    /// 主色淡底叠在页面底色上的不透明结果；实心 / 磨砂是气泡底色叠在垫底的页面底色上）。
    BoxDecoration bubbleSurface(WidgetTester tester) {
      final boxes = tester.widgetList<DecoratedBox>(
        find.descendant(of: panel, matching: find.byType(DecoratedBox)),
      );
      BoxDecoration? last;
      for (final b in boxes) {
        final d = b.decoration;
        if (d is BoxDecoration && d.color != null) last = d;
      }
      return last!;
    }

    testWidgets('0.2.12 按住说话浮层（微信直译 · 同色气泡版）：内容自适应的同色气泡 + 上方状态行 + 纯文字标签 + 紧贴大圆的两枚弧形胶囊', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      final theme = Theme.of(tester.element(find.byType(ChatInputBar)));
      final scheme = theme.colorScheme;
      final dark = theme.brightness == Brightness.dark;
      final sentBg = Color.alphaBlend(
        scheme.primary.withValues(alpha: dark ? 0.15 : 0.08),
        scheme.surface,
      );
      final screenW = tester.view.physicalSize.width / tester.view.devicePixelRatio;
      final screenH = tester.view.physicalSize.height / tester.view.devicePixelRatio;

      // ---- 气泡（评审 P0-1 / P0-2 / P0-3）：和聊天里“自己发的消息”气泡同一套渲染
      expect(panel, findsOneWidget);
      final surface = bubbleSurface(tester);
      expect(surface.color, sentBg, reason: '气泡和聊天里自己发的消息气泡同色');
      expect(surface.color, isNot(scheme.primary), reason: '不再是一整块主色');
      expect(surface.borderRadius, BorderRadius.circular(20), reason: '圆角 20');
      // 两层轻阴影，不再是 offset 16 / blur 34 的黑色厚底；在 68% 暗遮罩上 16% + 18% 仍会显出
      // 约 18% 的暗带（验收 §7-4 要求 ≤ 12%），先减到 10% / 8%，复评 P2-3 再减到 8% / 6%、
      // 第一层偏移 2 → 1（紧贴下沿 1.5dp 处实测从约 17% 降到 ≤ 12%）
      final deco =
          tester.widget<AnimatedContainer>(panel).decoration! as BoxDecoration;
      final shadows = deco.boxShadow!;
      expect(shadows, hasLength(2), reason: '未选中：两层轻阴影');
      expect(shadows[0].blurRadius, 6);
      expect(shadows[0].offset, const Offset(0, 1));
      expect(shadows[0].color.a, closeTo(.08, .01));
      expect(shadows[1].blurRadius, 20);
      expect(shadows[1].offset, const Offset(0, 8));
      expect(shadows[1].color.a, closeTo(.06, .01));
      expect(
        shadows[0].color.a + shadows[1].color.a,
        lessThanOrEqualTo(.14),
        reason: '两层加起来压在最暗处也只有 14% 以内，遮罩上不出现可见暗带',
      );
      // 空态：小气泡“说话中…”（正文 60% 透明度），不是固定全宽卡片
      final textWidget = tester.widget<Text>(
        find.byKey(const ValueKey('aip-hold-text')),
      );
      expect(textWidget.data, '说话中…');
      expect(textWidget.style!.color!.withValues(alpha: 1), scheme.onSurface);
      expect(textWidget.style!.color!.a, closeTo(.60, .02));
      // 0.2.14：正文和发送消息气泡同一份字体（移动端 15.5sp、常规字重 w400），不再是 20sp w600
      expect(textWidget.style!.fontSize, 15.5);
      expect(textWidget.style!.fontWeight, FontWeight.w400);
      final emptyWidth = tester.getRect(panel).width;
      expect(emptyWidth, lessThan(160), reason: '空态是小气泡');
      // 状态行在气泡上方 10dp：● 正在聆听 00:01 + 5 根小波形（12sp 白 66%）；气泡里没有头部行 /
      // 计时胶囊 / 点状波形
      final statusRow = find.byKey(const ValueKey('aip-hold-recording'));
      expect(statusRow, findsOneWidget);
      expect(find.byKey(const ValueKey('aip-hold-live')), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-hold-wave')), findsOneWidget);
      expect(find.text('正在聆听'), findsOneWidget);
      expect(
        find.descendant(of: panel, matching: find.text('正在聆听')),
        findsNothing,
        reason: '“正在聆听”移出气泡，放到上方状态行',
      );
      expect(
        find.descendant(
          of: panel,
          matching: find.byKey(const ValueKey('aip-hold-wave')),
        ),
        findsNothing,
        reason: '波形移出气泡',
      );
      final bubbleRect = tester.getRect(panel);
      final rowRect = tester.getRect(statusRow);
      expect(
        bubbleRect.top - rowRect.bottom,
        closeTo(10, .5),
        reason: '状态行在气泡上方 10dp',
      );
      expect(
        (rowRect.center.dx - screenW / 2).abs(),
        lessThan(1),
        reason: '状态行居中',
      );
      final listen = tester.widget<Text>(find.text('正在聆听'));
      expect(listen.style!.fontSize, 12);
      expect(listen.style!.color, Colors.white.withValues(alpha: .66));
      final duration = tester.widget<Text>(
        find.byKey(const ValueKey('aip-hold-duration')),
      );
      expect(duration.style!.fontSize, 12);
      expect(
        duration.style!.color,
        Colors.white.withValues(alpha: .66),
        reason: '计时去掉胶囊底，和状态行同色',
      );
      // 标签：纯文字无底无框，16sp w600 白 72%，带文字投影，在气泡下方 10dp
      expect(
        find.byKey(const ValueKey('aip-hold-label-pill')),
        findsNothing,
        reason: '不再有黑胶囊底',
      );
      expect(find.text('松手 发送'), findsOneWidget);
      final label = tester.widget<Text>(panelLabel);
      expect(label.data, '松手 发送');
      expect(label.style!.fontSize, 16);
      expect(label.style!.fontWeight, FontWeight.w600);
      expect(label.style!.color, Colors.white.withValues(alpha: .72));
      expect(label.style!.shadows, isNotEmpty, reason: '文字投影');
      expect(label.style!.shadows!.first.blurRadius, 6);
      final labelRect = tester.getRect(panelLabel);
      expect(
        labelRect.top - bubbleRect.bottom,
        closeTo(10, .5),
        reason: '标签在气泡下方 10dp',
      );
      // 位置锚点（评审 P0-7 / 验收 3）：标签文字底边 = 屏高 53%（413.4dp）；空态气泡中心在
      // 屏高 40–47%；标签底边到胶囊外沿顶留白 170–200dp
      expect(labelRect.bottom, closeTo(screenH * .53, .6), reason: '标签底边 = 屏高 53%');
      final centerPct = bubbleRect.center.dy / screenH;
      expect(
        centerPct,
        inInclusiveRange(.40, .47),
        reason: '空态气泡中心在屏高 40–47%',
      );
      const pillOuterTop = 780 - 118 - 12 - 52;
      expect(
        pillOuterTop - labelRect.bottom,
        inInclusiveRange(170, 200),
        reason: '标签底边到胶囊外沿顶的留白 170–200dp',
      );
      // 底部（评审 P0-5 / P0-6 / P1-1）：白色大圆 + 紧贴它的两枚弧形胶囊
      expect(dome, findsOneWidget);
      expect(find.byKey(const ValueKey('aip-hold-pill-cancel')), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-hold-pill-edit')), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-hold-mic')), findsOneWidget);
      final cancelCenter = tester.getCenter(cancelTarget);
      final toTextCenter = tester.getCenter(toTextTarget);
      expect(cancelCenter.dx, lessThan(screenW / 2), reason: '取消在左');
      expect(toTextCenter.dx, greaterThan(screenW / 2), reason: '编辑在右');
      expect(cancelCenter.dy, toTextCenter.dy);
      // 360×780：sag 118 → R≈196.29、中线半径≈234.29、中缝 36、内距 12、厚 52；
      // 两枚文字正中 (61.05, 656.44) / (298.95, 656.44)；胶囊外沿顶 = 780-118-12-52 = 598
      expect(cancelCenter.dx, closeTo(61.05, .05));
      expect(cancelCenter.dy, closeTo(656.44, .05));
      expect(toTextCenter.dx, closeTo(screenW - 61.05, .05));
      final domeRect = tester.getRect(dome);
      expect(domeRect.bottom, closeTo(screenH, .01));
      expect(domeRect.top, closeTo(pillOuterTop - 16, .01), reason: '容器顶到胶囊外沿留 16dp');
      expect(
        tester.getCenter(find.byKey(const ValueKey('aip-hold-mic'))).dx,
        closeTo(screenW / 2, 1),
        reason: '声波圆在屏幕正中',
      );
      // 胶囊文字：19sp w500 白 78%（未选中），没有图标；无障碍标签「松手取消 / 松手编辑」
      for (final target in [cancelTarget, toTextTarget]) {
        final pillLabel = tester.widget<Text>(
          find.descendant(of: target, matching: find.byType(Text)),
        );
        expect(pillLabel.style!.fontSize, 19);
        expect(pillLabel.style!.letterSpacing, .5);
        expect(pillLabel.style!.fontWeight, FontWeight.w500, reason: '未选中 w500');
        expect(pillLabel.style!.color!.withValues(alpha: 1), Colors.white);
        expect(pillLabel.style!.color!.a, closeTo(.78, .01), reason: '未选中白 78%');
        expect(
          find.descendant(of: target, matching: find.byType(Icon)),
          findsNothing,
          reason: '胶囊按钮只有文字，没有图标',
        );
      }
      List<String?> semLabels(Finder target) => tester
          .widgetList<Semantics>(
            find.descendant(of: target, matching: find.byType(Semantics)),
          )
          .map((s) => s.properties.label)
          .toList();
      expect(semLabels(cancelTarget), contains('松手取消'));
      expect(semLabels(toTextTarget), contains('松手编辑'));
      // 胶囊状态直接读 _HoldTarget / _HoldPill 的公开字段：画出来的弧形胶囊由弧带层的
      // _HoldPill 负责（未选中白 16%、选中强调色 88% + 柔光晕 40% blur 12、对侧压暗白 10%）
      dynamic targetState(Finder target) => tester.widget(target);
      expect(targetState(cancelTarget).active, isFalse);
      expect(targetState(toTextTarget).active, isFalse);
      expect(targetState(cancelTarget).color, const Color(0xFFF0565F));
      expect(targetState(toTextTarget).color, const Color(0xFF7383F5));
      final cancelPill = tester.widget<CustomPaint>(
        find.byKey(const ValueKey('aip-hold-pill-cancel')),
      );
      expect((cancelPill.painter as dynamic).t, 0.0, reason: '未选中');
      expect((cancelPill.painter as dynamic).dim, 0.0, reason: '对侧也没选中');
      // 实时文字：出字后气泡宽度随内容变（两行约 236–260dp），文字用 onSurface 正文色
      peer.partial(0, '今天下午三点开会，记得带上资料');
      await settle(tester, 4);
      expect(panelText(tester), '今天下午三点开会，记得带上资料');
      final twoLineWidth = tester.getRect(panel).width;
      expect(
        twoLineWidth,
        inInclusiveRange(236, 260),
        reason: '两行气泡宽 236–260dp（360dp 屏）',
      );
      expect(twoLineWidth, greaterThan(emptyWidth), reason: '宽度随内容变化');
      final body = tester.widget<Text>(find.byKey(const ValueKey('aip-hold-text')));
      expect(body.style!.color!.withValues(alpha: 1), scheme.onSurface);
      expect(body.style!.color!.a, 1);
      // 滑到「取消」：标签纯文字变亮带红色（无底无框）；气泡只加 ≤18% 的红色外发光；
      // 左枚整枚变红（88%），右枚压暗到白 10%
      await moveToTarget(tester, finger, cancelTarget);
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.widget<Text>(panelLabel).data, '松手 取消');
      final cancelLabel = tester.widget<Text>(panelLabel);
      final cancelHsl = HSLColor.fromColor(cancelLabel.style!.color!);
      expect(
        cancelHsl.hue < 25 || cancelHsl.hue > 330,
        isTrue,
        reason: '标签选中时带取消强调色',
      );
      expect(cancelLabel.style!.color!.a, closeTo(.95, .01), reason: '选中时提亮');
      final cancelDeco =
          tester.widget<AnimatedContainer>(panel).decoration! as BoxDecoration;
      expect(cancelDeco.boxShadow, hasLength(3), reason: '选中时多一层同色外发光');
      expect(
        cancelDeco.boxShadow!.last.color.a,
        lessThanOrEqualTo(.18),
        reason: '气泡光晕 ≤ 18%',
      );
      expect(targetState(cancelTarget).active, isTrue);
      expect(targetState(toTextTarget).active, isFalse);
      expect(targetState(cancelTarget).dimmed, isFalse);
      expect(targetState(toTextTarget).dimmed, isTrue, reason: '选中取消时对侧压暗');
      expect(
        tester
            .widget<Text>(
              find.descendant(of: cancelTarget, matching: find.byType(Text)),
            )
            .style!
            .fontWeight,
        FontWeight.w700,
        reason: '选中 w700',
      );
      expect(
        tester
            .widget<Text>(
              find.descendant(of: toTextTarget, matching: find.byType(Text)),
            )
            .style!
            .color!
            .a,
        closeTo(.62, .01),
        reason: '对侧文字也压暗',
      );
      final activeCancelPill = tester.widget<CustomPaint>(
        find.byKey(const ValueKey('aip-hold-pill-cancel')),
      );
      final activeEditPill = tester.widget<CustomPaint>(
        find.byKey(const ValueKey('aip-hold-pill-edit')),
      );
      expect((activeCancelPill.painter as dynamic).t, 1.0);
      expect((activeEditPill.painter as dynamic).dim, 1.0);
      // 滑到「编辑」：文案「松手 编辑」（不带“（不发送）”），靛蓝系
      await moveToTarget(tester, finger, toTextTarget);
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.widget<Text>(panelLabel).data, '松手 编辑');
      expect(find.textContaining('不发送'), findsNothing);
      final editLabel = tester.widget<Text>(panelLabel);
      final editHsl = HSLColor.fromColor(editLabel.style!.color!);
      expect(
        editHsl.hue > 200 && editHsl.hue < 280,
        isTrue,
        reason: '标签选中时带编辑强调色（靛蓝）',
      );
      expect(targetState(toTextTarget).active, isTrue);
      expect(targetState(cancelTarget).active, isFalse, reason: '滑走后「取消」恢复未选中');
      expect(targetState(cancelTarget).dimmed, isTrue);
      expect(targetState(toTextTarget).dimmed, isFalse);

      // 滑回取消再松手：碎裂动画后收掉，聆听指示、波形、声波圆都没了
      await moveToTarget(tester, finger, cancelTarget);
      await tester.pump(const Duration(milliseconds: 200));
      await holdLongEnough(tester, finger);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.byKey(const ValueKey('aip-hold-shatter')), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.runAsync(() async {});
      await tester.pump();
      expect(panel, findsNothing);
      expect(find.byKey(const ValueKey('aip-hold-live')), findsNothing);
      expect(find.byKey(const ValueKey('aip-hold-wave')), findsNothing);
      expect(find.byKey(const ValueKey('aip-hold-mic')), findsNothing);
      expect(peer.got('cancel'), isTrue);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    /// WCAG 对比度（1～21）。
    double contrast(Color a, Color b) {
      final la = a.computeLuminance();
      final lb = b.computeLuminance();
      final hi = la > lb ? la : lb;
      final lo = la > lb ? lb : la;
      return (hi + 0.05) / (lo + 0.05);
    }

    testWidgets('0.2.12 实时文字平滑出字（打字机式）：上游一次回来好几个字也逐字出，220ms 缓动追平、单帧最多 2 个字；松手后直接显示完整文字', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      const first = '明天下午三点开会记得';
      // 上游一次回来 10 个字（以前整段一下蹦出来）
      peer.partial(0, first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final early = panelText(tester);
      expect(early.length, inInclusiveRange(1, first.length - 1), reason: '逐字出：不是一下子整段蹦出来');
      expect(first.startsWith(early), isTrue, reason: '按顺序从第一个字开始出');
      // 每 16ms 一帧：每次最多新增 2 个字，单调递增，不闪不回退；约 220ms 缓动追平
      var prev = early;
      var frames = 0;
      for (var i = 0; i < 24 && prev != first; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        final now = panelText(tester);
        expect(now.length - prev.length, inInclusiveRange(0, 2), reason: '单帧最多 2 个字（第 ${i + 1} 帧）');
        expect(now.startsWith(prev), isTrue, reason: '已经出来的字不闪不回退');
        prev = now;
        frames++;
      }
      expect(prev, first, reason: '约 220ms（缓动尾巴收完）内追平');
      expect(frames, lessThanOrEqualTo(16), reason: '不落后真实结果太多（20ms + 16 帧 ≈ 276ms 内出完）');
      expect(frames, greaterThanOrEqualTo(5), reason: '10 个字至少 5 帧，是逐字追平不是瞬显');
      // 接着又来一段（partial 越来越长）：前面的字不动，接着出新的
      const second = '明天下午三点开会记得带上资料';
      peer.partial(0, second);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final mid = panelText(tester);
      expect(mid.length, greaterThanOrEqualTo(first.length));
      expect(mid.length, lessThan(second.length), reason: '新字也是逐个出');
      expect(second.startsWith(mid), isTrue);
      await tester.pump(const Duration(milliseconds: 260));
      expect(panelText(tester), second);
      // 还在出字时松手：过渡到“正在发送…”立刻显示完整的目标文字，不等出字
      peer.partial(0, '明天下午三点开会记得带上资料和笔记本');
      await tester.pump();
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(panelStatus(tester), '正在发送…');
      expect(panelText(tester), '明天下午三点开会记得带上资料和笔记本', reason: '松手过渡显示完整文字');
      // 最终结果逐字准确：定稿后的整句（含标点）原样显示、原样发出
      peer.finalText(0, '明天下午三点开会，记得带上资料和笔记本。');
      peer.done('stop');
      await settle(tester);
      expect(panelStatus(tester), '已发送');
      expect(panelText(tester), '明天下午三点开会，记得带上资料和笔记本。');
      expect(sent.single.text, '明天下午三点开会，记得带上资料和笔记本。');
      await finishUp(tester);
    });

    testWidgets('0.2.12 上游改写了前面的字（错词修正）：屏幕上相同的开头留着，改的地方重新逐个出；没出完就取消，碎裂的是完整的那句', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '你是谁么模型');
      await settle(tester, 4);
      expect(panelText(tester), '你是谁么模型');
      // 上游修正成“你是什么模型”：共同前缀“你是”不动，后面重新出
      peer.partial(0, '你是什么模型');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final mid = panelText(tester);
      expect(mid.startsWith('你是'), isTrue, reason: '相同的开头不闪');
      expect(mid.length, inInclusiveRange(2, 5));
      expect('你是什么模型'.startsWith(mid), isTrue);
      await tester.pump(const Duration(milliseconds: 260));
      expect(panelText(tester), '你是什么模型');
      // 带标点的尾巴：同样 220ms 缓动追平，标点不额外停顿
      peer.partial(0, '你是什么模型？');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(panelText(tester), '你是什么模型', reason: '缓动尾巴还没收完，不提前出标点');
      await tester.pump(const Duration(milliseconds: 160));
      expect(panelText(tester), '你是什么模型？');
      // 又回来一长段，还没出完就滑到取消松手：碎裂层用的是完整的那句（不是出到一半的前缀）
      peer.partial(0, '你是什么模型？我想问一下今天的天气怎么样');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(panelText(tester).length, lessThan('你是什么模型？我想问一下今天的天气怎么样'.length));
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final shatter = tester.widget(find.byKey(const ValueKey('aip-hold-shatter')));
      expect(
        (shatter as dynamic).text,
        '你是什么模型？我想问一下今天的天气怎么样',
        reason: '碎裂的是完整的那句，不是出到一半的前缀',
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      await tester.runAsync(() async {});
      await tester.pump();
      expect(panel, findsNothing);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    testWidgets('0.2.12 识别气泡和发送消息气泡同色（深色主题）：主色 15% 淡底叠在页面底色上，文字用正文色，对比度足够', (
      tester,
    ) async {
      final dark = ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF4D5C92),
          brightness: Brightness.dark,
        ),
      );
      await open(tester, theme: dark);
      await holdInput(tester);
      final cs = dark.colorScheme;
      final deco = bubbleSurface(tester);
      final expected = Color.alphaBlend(
        cs.primary.withValues(alpha: 0.15),
        cs.surface,
      );
      expect(deco.color, expected, reason: '深色主题：和聊天里自己发的消息气泡同色');
      expect(deco.color, isNot(cs.primary));
      expect(deco.color!.a, 1.0, reason: '叠在页面底色上，浮层盖着暗色遮罩也不变透');
      final style = tester
          .widget<Text>(find.byKey(const ValueKey('aip-hold-text')))
          .style!;
      expect(style.color!.withValues(alpha: 1), cs.onSurface);
      expect(contrast(style.color!, deco.color!), greaterThanOrEqualTo(4.5));
      // 气泡上方的状态行（正在聆听 / 计时 / 小波形）在遮罩上，统一白色 66%
      final duration = tester.widget<Text>(
        find.byKey(const ValueKey('aip-hold-duration')),
      );
      expect(duration.style!.color, Colors.white.withValues(alpha: .66));
      await finishUp(tester);
    });

    testWidgets('0.2.12 复评 P1-1：浅色主题识别气泡和聊天里用户气泡同色（都走 chatSentBubbleColors：主色 8% 叠页面底色）', (
      tester,
    ) async {
      await open(tester);
      final cs = Theme.of(
        tester.element(find.byType(ChatInputBar)),
      ).colorScheme;
      final expected = Color.alphaBlend(
        cs.primary.withValues(alpha: 0.08),
        cs.surface,
      );
      final (finger, peer) = await holdInput(tester);
      final deco = bubbleSurface(tester);
      expect(deco.color, expected, reason: '浅色识别气泡 = 主色 8% 叠页面底色（chatSentBubbleColors）');
      // 聊天里用户气泡（ChatMessageWidget）调的是同一个 chatSentBubbleColors，
      // 见 test/features/chat/widgets/chat_bubble_style_overrides_test.dart 的 0.2.12 用例
      expect(deco.color, isNot(cs.primary));
      expect(deco.color!.a, 1.0, reason: '不透明，浮层盖着暗色遮罩也不变透');
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await settle(tester, 12);
      await finishUp(tester);
    });

    testWidgets('0.2.14 语音识别气泡正文和发送消息气泡同一份字体（浅色）：15.5sp 常规字重 w400、行高 1.4，不再 20sp w600；取消碎裂层同一份样式', (
      tester,
    ) async {
      await open(tester);
      final ctx = tester.element(find.byType(ChatInputBar));
      final theme = Theme.of(ctx);
      final (finger, peer) = await holdInput(tester);
      final emptyStyle = tester
          .widget<Text>(find.byKey(const ValueKey('aip-hold-text')))
          .style!;
      expect(emptyStyle.fontWeight, FontWeight.w400, reason: '空态占位也是常规字重');
      expect(emptyStyle.fontSize, 15.5);
      peer.partial(0, '明天下午三点开会，记得带上资料');
      await settle(tester, 4);
      final body = tester
          .widget<Text>(find.byKey(const ValueKey('aip-hold-text')))
          .style!;
      expect(
        body.fontWeight,
        FontWeight.w400,
        reason: '和发送消息气泡正文一样是常规字重（用户反馈“语音输入的字体那么粗”，不再 w600）',
      );
      expect(
        body.fontSize,
        15.5,
        reason: '和发送消息气泡正文字号一致（移动端 15.5sp，不再 20sp）',
      );
      expect(body.height, 1.4);
      expect(body.color!.a, 1);
      // 发送消息气泡正文 = 主题 bodyMedium（w400）+ 15.5sp + 行高 1.4（chatSentBubbleTextStyle，
      // 见 lib/features/chat/widgets/chat_surface.dart；test/features/chat/widgets/
      // chat_bubble_style_overrides_test.dart 的 0.2.14 用例把真实用户气泡和它逐项比对）。
      expect(
        body.fontWeight,
        theme.textTheme.bodyMedium!.fontWeight,
        reason: '字重 = 主题 bodyMedium（发送消息气泡正文的常规字重）',
      );
      expect(body.fontSize, 15.5);
      expect(body.letterSpacing, theme.textTheme.bodyMedium!.letterSpacing);
      expect(body.fontFamilyFallback, theme.textTheme.bodyMedium!.fontFamilyFallback);
      // 取消：碎裂层（TextPainter 直接画字）用同一份样式，字形和颜色都一致
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final shatter = tester.widget(
        find.byKey(const ValueKey('aip-hold-shatter')),
      );
      final shatterStyle = (shatter as dynamic).style as TextStyle;
      expect(shatterStyle.fontWeight, body.fontWeight, reason: '碎裂层字重和气泡正文一致');
      expect(shatterStyle.fontSize, body.fontSize, reason: '碎裂层字号和气泡正文一致');
      expect(shatterStyle.height, body.height);
      expect(shatterStyle.letterSpacing, body.letterSpacing);
      expect(shatterStyle.color, body.color);
      await settle(tester, 12);
      await finishUp(tester);
    });

    testWidgets('0.2.14 语音识别气泡正文和发送消息气泡同一份字体（深色）：15.5sp 常规字重 w400；取消碎裂层同一份样式', (
      tester,
    ) async {
      final dark = ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF4D5C92),
          brightness: Brightness.dark,
        ),
      );
      await open(tester, theme: dark);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '明天下午三点开会，记得带上资料');
      await settle(tester, 4);
      final body = tester
          .widget<Text>(find.byKey(const ValueKey('aip-hold-text')))
          .style!;
      expect(body.fontWeight, FontWeight.w400, reason: '深色也是常规字重');
      expect(body.fontSize, 15.5, reason: '深色也是 15.5sp');
      expect(body.height, 1.4);
      expect(
        body.fontWeight,
        Theme.of(
              tester.element(find.byType(ChatInputBar)),
            ).textTheme.bodyMedium!.fontWeight ??
            FontWeight.w400,
      );
      expect(body.color!.withValues(alpha: 1), dark.colorScheme.onSurface);
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final shatter = tester.widget(
        find.byKey(const ValueKey('aip-hold-shatter')),
      );
      final shatterStyle = (shatter as dynamic).style as TextStyle;
      expect(shatterStyle.fontWeight, body.fontWeight);
      expect(shatterStyle.fontSize, body.fontSize);
      expect(shatterStyle.color, body.color);
      await settle(tester, 12);
      await finishUp(tester);
    });

    testWidgets('0.2.12 复评 P2-1：浮层显示期间输入栏隐掉（不透明度 0），遮罩下不再透出胶囊端头 / 发送圆钮；收起后恢复', (
      tester,
    ) async {
      await open(tester);
      final barVis = find.byKey(const ValueKey('aip-input-bar-visibility'));
      expect(barVis, findsOneWidget);
      expect(tester.widget<Opacity>(barVis).opacity, 1);
      final (finger, peer) = await holdInput(tester);
      expect(
        tester.widget<Opacity>(barVis).opacity,
        0,
        reason: '按住说话浮层显示时输入栏不画',
      );
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await settle(tester, 12);
      expect(panel, findsNothing);
      expect(
        tester.widget<Opacity>(barVis).opacity,
        1,
        reason: '浮层收起后输入栏恢复显示',
      );
      await finishUp(tester);
    });

    testWidgets('0.2.12 复评 P2-2：状态行小波形静止高度 6dp、间距 2dp（静音时不再像一排省略号）', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      final wave = tester.widget<CustomPaint>(
        find.descendant(
          of: find.byKey(const ValueKey('aip-hold-wave')),
          matching: find.byType(CustomPaint),
        ),
      );
      expect(wave.size, const Size(20.5, 12), reason: '5 根 2.5dp 宽 + 4 个 2dp 间距');
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await settle(tester, 12);
      await finishUp(tester);
    });

    testWidgets('0.2.12 复评 P2-4：系统底部导航条占位时白色大圆 / 胶囊抬到导航条上沿（完整露出 118dp），气泡锚点按内容高度算，命中区同步', (
      tester,
    ) async {
      await open(tester);
      tester.view.viewPadding = const FakeViewPadding(bottom: 72); // 24dp @3x
      await tester.pump();
      final (finger, peer) = await holdInput(tester);
      const screenH = 780.0;
      const contentH = screenH - 24;
      final domeRect = tester.getRect(dome);
      expect(
        domeRect.bottom,
        closeTo(contentH, .01),
        reason: '弧带底边落在导航条上沿（不再被黑色导航条裁掉）',
      );
      final cancelCenter = tester.getCenter(cancelTarget);
      expect(cancelCenter.dy, closeTo(656.44 - 24, .05), reason: '胶囊随之上抬 24dp');
      expect(tester.getCenter(toTextTarget).dy, closeTo(656.44 - 24, .05));
      final labelRect = tester.getRect(panelLabel);
      expect(
        labelRect.bottom,
        closeTo(contentH * .53, .6),
        reason: '标签底边 = 内容高度（去掉导航条）的 53%',
      );
      final bubbleRect = tester.getRect(panel);
      expect(
        bubbleRect.center.dy / contentH,
        inInclusiveRange(.40, .47),
        reason: '空态气泡中心在内容高度 40–47%',
      );
      final pillOuterTop = contentH - 118 - 12 - 52;
      expect(
        pillOuterTop - labelRect.bottom,
        inInclusiveRange(170, 200),
        reason: '标签底边到胶囊外沿顶的留白 170–200dp',
      );
      // 命中区跟着抬：手指移到抬高后的取消胶囊正中（不是控件坐标），标签切到「松手 取消」
      await finger.moveTo(const Offset(61.05, 656.44 - 24));
      await tester.pump(const Duration(milliseconds: 120));
      expect(tester.widget<Text>(panelLabel).data, '松手 取消');
      // 键盘收起过程中（viewInsets 从大到 0）：弧带底边 = max(键盘高度, 导航条 24dp)，
      // 键盘低于导航条高度后停在导航条上沿，不会掉到导航条下面（复评 P2-5 的“无跳动”）
      for (final kb in [60.0, 24.0, 12.0, 0.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: kb * 3);
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          tester.getRect(dome).bottom,
          closeTo(screenH - (kb < 24.0 ? 24.0 : kb), .01),
          reason: '键盘 $kb dp 时弧带底边 = max(键盘, 导航条)',
        );
      }
      await holdLongEnough(tester, finger);
      await settle(tester, 12);
      await finishUp(tester);
    });

    testWidgets('0.2.13 第二次按住说话：浮层刚出现时不能闪出上一次的识别结果（第一次“甲”，第二次开始显示“说话中…”）', (
      tester,
    ) async {
      await open(tester);
      // 第一次：识别出“甲”，松手发送，“已发送”后浮层淡出
      final (finger, peer) = await holdInput(tester);
      capture.speak(5);
      peer.partial(0, '甲');
      await settle(tester, 4);
      expect(panelText(tester), '甲');
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      peer.finalText(0, '甲。');
      peer.done('stop');
      await settle(tester);
      expect(sent, hasLength(1));
      expect(sent.single.text, '甲。');
      expect(panelStatus(tester), '已发送');
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(panel, findsNothing);
      expect(text.text, '');
      expect(asr.isActive, isFalse);
      expect(asr.transcript, '甲。', reason: '识别服务里还留着上一次的定稿文字');

      // 第二次按住：让这次的麦克风权限检查慢一点——模拟真机上浮层出现后、
      // 新一次识别会话真正开始前的那几十到几百毫秒
      final gate = Completer<PermissionStatus>();
      debugAipMicrophonePermission = () async => gate.future;
      expect(holdLayer, findsOneWidget);
      final finger2 = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320)); // 长按 300ms：浮层出现
      await tester.pump();
      expect(panel, findsOneWidget);
      expect(find.text('甲。'), findsNothing, reason: '不能闪出上一次的识别结果');
      expect(find.text('甲'), findsNothing, reason: '不能闪出上一次的半句');
      expect(panelText(tester), '说话中…', reason: '新一次还没出字：空态小气泡');
      expect(find.byKey(const ValueKey('aip-hold-shatter')), findsNothing);

      // 新一次会话正常开始：显示这一次的内容“乙”，松手发送的是“乙。”
      gate.complete(PermissionStatus.granted);
      await settle(tester);
      expect(asr.isListening, isTrue);
      final peer2 = peers.last;
      capture.speak(3);
      peer2.partial(0, '乙');
      await settle(tester, 4);
      expect(panelText(tester), '乙');
      await tester.pump(const Duration(milliseconds: 720));
      await holdLongEnough(tester, finger2);
      await settle(tester, 4);
      expect(panelStatus(tester), '正在发送…');
      peer2.finalText(0, '乙。');
      peer2.done('stop');
      await settle(tester);
      expect(sent, hasLength(2));
      expect(sent.last.text, '乙。');
      expect(panelText(tester), '乙。');
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(panel, findsNothing);
      await finishUp(tester);
    });

    testWidgets('0.2.13 上一次“已发送”还没淡完就又按住：旧面板先收掉，新浮层重新出现、显示新一次的内容', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      capture.speak(5);
      peer.partial(0, '甲');
      await settle(tester, 4);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      peer.finalText(0, '甲。');
      peer.done('stop');
      await settle(tester);
      expect(sent, hasLength(1));
      expect(panelStatus(tester), '已发送');
      expect(panelText(tester), '甲。');

      // 还没等“已发送”停完 / 淡出（650ms + 180ms），马上再按住
      expect(holdLayer, findsOneWidget);
      final finger2 = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester);
      expect(panel, findsOneWidget, reason: '新一次按住要有自己的浮层');
      expect(find.text('已发送'), findsNothing, reason: '旧的“已发送”状态不能留着');
      expect(find.text('甲。'), findsNothing, reason: '不能显示上一次的文字');
      expect(panelText(tester), '说话中…');
      expect(asr.isListening, isTrue);
      final peer2 = peers.last;
      peer2.partial(0, '乙');
      await settle(tester, 4);
      expect(panelText(tester), '乙');
      // 旧“已发送”的定时器原本会在这段时间里把面板收掉——新浮层必须还在
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump();
      expect(panel, findsOneWidget, reason: '旧定时器不能把新浮层收掉');
      expect(panelText(tester), '乙');
      await holdLongEnough(tester, finger2);
      await settle(tester, 4);
      peer2.finalText(0, '乙。');
      peer2.done('stop');
      await settle(tester);
      expect(sent, hasLength(2));
      expect(sent.last.text, '乙。');
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(panel, findsNothing);
      await finishUp(tester);
    });

    testWidgets('0.2.12 识别气泡跟用户的聊天气泡设置走：实心样式时和聊天里自己发的消息气泡一样', (
      tester,
    ) async {
      await open(tester);
      // 说明：实心 / 自定义样式要在按住之前设好。按住说话开始时会 unawaited 地写一次
      // “按住提示已看过”（markAipHoldTalkHintSeen），这次写入在测试的假时钟里跑 drift
      // 事务、不会完成，会堵住 BusinessPreferences 的串行写队列；之后再写设置就会一直等。
      await tester.runAsync(
        () => settings.setChatMessageBackgroundStyle(
          ChatMessageBackgroundStyle.solid,
        ),
      );
      await tester.pump();
      final cs = Theme.of(
        tester.element(find.byType(ChatInputBar)),
      ).colorScheme;
      final (finger, peer) = await holdInput(tester);
      final deco = bubbleSurface(tester);
      expect(
        deco.color,
        cs.surfaceContainerHigh,
        reason: '实心样式：和聊天里自己发的消息气泡同色（resolveBubbleStyle 的默认背景）',
      );
      expect(contrast(cs.onSurface, deco.color!), greaterThanOrEqualTo(4.5));
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await settle(tester, 12);
      await finishUp(tester);
    });

    testWidgets('0.2.12 识别气泡跟用户的聊天气泡设置走：自定义背景 0xFF112233 / 文字 0xFFFFFFFF 时同步变化', (
      tester,
    ) async {
      await open(tester);
      await tester.runAsync(() async {
        await settings.setChatMessageBackgroundStyle(
          ChatMessageBackgroundStyle.solid,
        );
        await settings.setChatBubbleStyleOverridesFor(
          ChatBubbleStyleTarget.user,
          const ChatBubbleStyleOverrides(
            backgroundArgbLight: 0xFF112233,
            textArgbLight: 0xFFFFFFFF,
          ),
        );
      });
      await tester.pump();
      final (finger, peer) = await holdInput(tester);
      final deco = bubbleSurface(tester);
      expect(deco.color, const Color(0xFF112233));
      final style = tester
          .widget<Text>(find.byKey(const ValueKey('aip-hold-text')))
          .style!;
      expect(style.color!.withValues(alpha: 1), const Color(0xFFFFFFFF));
      expect(contrast(style.color!, deco.color!), greaterThanOrEqualTo(4.5));
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await settle(tester, 12);
      await finishUp(tester);
    });

    testWidgets('0.2.11 取消碎裂：松手后文字碎成粒子飘散淡出（约 380ms），期间不跳字不重叠，结束后文字清掉、取消照常', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '明天下午三点开会，麻烦大家提前准备好材料');
      await settle(tester, 4);
      expect(panelText(tester), '明天下午三点开会，麻烦大家提前准备好材料');
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      // 第 1 帧：碎裂层出现；原来的整段文字被藏起来（不叠一份、不重叠），也不闪成“说话中…”
      expect(find.byKey(const ValueKey('aip-hold-shatter')), findsOneWidget);
      final hiddenText = find.ancestor(
        of: find.byKey(const ValueKey('aip-hold-text')),
        matching: find.byType(Opacity),
      );
      expect(hiddenText, findsWidgets);
      expect(
        tester.widgetList<Opacity>(hiddenText).any((o) => o.opacity == 0),
        isTrue,
        reason: '碎裂时不再叠一份完整文字',
      );
      expect(find.text('说话中…'), findsNothing);
      expect(tester.widget<Text>(panelLabel).data, '松手 取消');
      expect(sent, isEmpty);
      // 动画进行中（约 200ms）：仍在碎裂，面板还在
      await tester.pump(const Duration(milliseconds: 180));
      expect(panel, findsOneWidget);
      expect(find.byKey(const ValueKey('aip-hold-shatter')), findsOneWidget);
      expect(find.text('说话中…'), findsNothing);
      expect(tester.widget<Text>(panelLabel).data, '松手 取消');
      // 约 420ms 后：面板和碎裂层彻底清掉，没有残留文字，输入框仍为空
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      await tester.runAsync(() async {});
      await tester.pump();
      expect(peer.got('cancel'), isTrue, reason: '取消逻辑照常执行，不等动画');
      expect(panel, findsNothing);
      expect(find.byKey(const ValueKey('aip-hold-shatter')), findsNothing);
      expect(find.text('说话中…'), findsNothing);
      expect(text.text, '');
      expect(sent, isEmpty);
      expect(asr.isActive, isFalse);
      await finishUp(tester);
    });

    testWidgets('0.2.11 取消时还没出字：不播碎裂，面板快速淡出，标签不跳回“松手 发送”', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      expect(find.text('说话中…'), findsOneWidget);
      await moveToTarget(tester, finger, cancelTarget);
      await holdLongEnough(tester, finger);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.byKey(const ValueKey('aip-hold-shatter')), findsNothing,
          reason: '没有文字就没有碎裂');
      expect(panel, findsOneWidget, reason: '90ms 淡出中');
      expect(tester.widget<Text>(panelLabel).data, '松手 取消');
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      await tester.runAsync(() async {});
      await tester.pump();
      expect(panel, findsNothing);
      expect(peer.got('cancel'), isTrue);
      expect(sent, isEmpty);
      expect(text.text, '');
      await finishUp(tester);
    });

    testWidgets('0.2.11 松手过渡：聆听指示收起，状态行用圆底图标 + “正在发送… / 已发送”', (
      tester,
    ) async {
      await open(tester);
      final (finger, peer) = await holdInput(tester);
      peer.partial(0, '好');
      await settle(tester, 2);
      await holdLongEnough(tester, finger);
      await settle(tester, 4);
      expect(panelStatus(tester), '正在发送…');
      expect(find.byKey(const ValueKey('aip-hold-live')), findsNothing);
      expect(find.byKey(const ValueKey('aip-hold-status-badge')), findsOneWidget);
      peer.finalText(0, '好。');
      peer.done('stop');
      await settle(tester);
      expect(panelStatus(tester), '已发送');
      final badge = tester.widget<AnimatedContainer>(
        find.byKey(const ValueKey('aip-hold-status-badge')),
      );
      expect(badge.decoration, isNotNull);
      expect(sent.map((s) => s.text), ['好。']);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(panel, findsNothing);
      await finishUp(tester);
    });

    testWidgets('0.2.11 太短提示：居中毛玻璃胶囊（圆角 14），面板先收起再出提示', (tester) async {
      await open(tester);
      final finger = await tester.startGesture(tester.getCenter(holdLayer));
      await tester.pump(const Duration(milliseconds: 320));
      await settle(tester, 2);
      await finger.up();
      await settle(tester, 4);
      final toast = find.byKey(const ValueKey('aip-hold-toast'));
      expect(toast, findsOneWidget);
      final deco = tester.widget<Container>(toast).decoration! as BoxDecoration;
      expect(deco.borderRadius, BorderRadius.circular(14));
      expect(panel, findsNothing);
      expect(sent, isEmpty);
      await finishUp(tester);
    });

    // ---------------------------------------------------------------- 0.2.12 效果图（真实组件渲染）

    final shotDir = Platform.environment['AIP_SCREENSHOT_DIR'];

    testWidgets(
      '0.2.12 效果图：用真实 Flutter 组件渲染各状态到 PNG（仅设置 AIP_SCREENSHOT_DIR 时运行）',
      skip: shotDir == null || shotDir.isEmpty,
      (tester) async {
        // 测试默认字体是全方块（Ahem）；加载系统里的等线字体给截图用。
        // 取消碎裂那一层是用 TextPainter 直接画的（没带主题字体，走默认的 Roboto），也一并换上。
        await tester.runAsync(() async {
          for (final family in ['ShotFont', 'Roboto', 'Ahem']) {
            final loader = FontLoader(family);
            for (final name in ['Deng.ttf', 'Dengb.ttf', 'Dengl.ttf']) {
              final f = File('C:/Windows/Fonts/$name');
              if (!f.existsSync()) continue;
              loader.addFont(
                Future.value(ByteData.sublistView(f.readAsBytesSync())),
              );
            }
            await loader.load();
          }
          // 图标字体（Lucide）：测试环境不会自动加载依赖包里的字体
          final lucide = File(
            'C:/dev/toolchain/pub-cache/hosted/pub.dev/'
            'lucide_icons_flutter-3.1.21/assets/lucide.ttf',
          );
          if (lucide.existsSync()) {
            for (final family in [
              'packages/lucide_icons_flutter/Lucide',
              'Lucide',
            ]) {
              final loader = FontLoader(family)
                ..addFont(
                  Future.value(ByteData.sublistView(lucide.readAsBytesSync())),
                );
              await loader.load();
            }
          }
        });
        Future<void> shot(String name) async {
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(const ValueKey('aip-shot-root')),
          );
          await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 2);
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            image.dispose();
            final out = Directory(shotDir!)..createSync(recursive: true);
            File('${out.path}/$name.png')
                .writeAsBytesSync(data!.buffer.asUint8List());
          });
        }

        await open(
          tester,
          theme: ThemeData(
            useMaterial3: true,
            fontFamily: 'ShotFont',
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF4D5C92),
            ).copyWith(
              primary: const Color(0xFF4D5C92),
              onPrimary: Colors.white,
            ),
          ),
        );

        // 01 刚按住：还没出字（“说话中…” + 空波形）
        var (finger, peer) = await holdInput(tester);
        await tester.pump(const Duration(milliseconds: 400));
        await shot('real-01-listening-empty');

        // 02 边说边出字 + 波形
        capture.speak(5);
        peer.partial(0, '今天下午三点开会');
        await settle(tester, 4);
        capture.speak(3);
        peer.partial(0, '今天下午三点开会，记得带上资料');
        await settle(tester, 4);
        await tester.pump(const Duration(milliseconds: 420));
        await shot('real-02-listening-text');

        // 03 滑到「取消」
        await moveToTarget(tester, finger, cancelTarget);
        await tester.pump(const Duration(milliseconds: 260));
        await shot('real-03-cancel-selected');

        // 04 滑到「编辑」
        await moveToTarget(tester, finger, toTextTarget);
        await tester.pump(const Duration(milliseconds: 260));
        await shot('real-04-edit-selected');

        // 05 取消松手：文字碎裂飘散中（约 80ms / 380ms）
        await moveToTarget(tester, finger, cancelTarget);
        await tester.pump(const Duration(milliseconds: 200));
        await holdLongEnough(tester, finger);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        await shot('real-05-cancel-shatter');
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        await tester.runAsync(() async {});
        await tester.pump();
        expect(panel, findsNothing);
        await finishUp(tester);

        // 06 松手编辑：已转成文字（文字留在输入框）——先拍这一张：发送之后输入栏会重新取焦，
        // 按住说话层要等输入框空出来、失去焦点才回来
        (finger, peer) = await holdInput(tester);
        peer.partial(0, '先记下来，回头再改');
        await settle(tester, 2);
        await moveToTarget(tester, finger, toTextTarget);
        await holdLongEnough(tester, finger);
        await settle(tester, 4);
        peer.finalText(0, '先记下来，回头再改。');
        peer.done('stop');
        await settle(tester);
        expect(panelStatus(tester), '已转成文字');
        await tester.pump(const Duration(milliseconds: 80));
        await shot('real-08-edited');
        await finishUp(tester);
        // 清空输入框、收回焦点，回到能按住说话的状态
        text.clear();
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump();
        await settle(tester, 2);
        await tester.pump(const Duration(milliseconds: 300));

        // 07 松手发送：正在发送…
        (finger, peer) = await holdInput(tester);
        peer.partial(0, '好的，我马上到');
        await settle(tester, 2);
        await holdLongEnough(tester, finger);
        await settle(tester, 4);
        expect(panelStatus(tester), '正在发送…');
        await tester.pump(const Duration(milliseconds: 200));
        await shot('real-06-sending');

        // 08 已发送
        peer.finalText(0, '好的，我马上到。');
        peer.done('stop');
        await settle(tester);
        expect(panelStatus(tester), '已发送');
        await tester.pump(const Duration(milliseconds: 80));
        await shot('real-07-sent');
        await finishUp(tester);

        // 09–11 暗色主题（验收 §7-12）：同样的气泡 / 位置 / 大圆 / 胶囊
        await open(
          tester,
          theme: ThemeData(
            useMaterial3: true,
            brightness: Brightness.dark,
            fontFamily: 'ShotFont',
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF4D5C92),
              brightness: Brightness.dark,
            ),
          ),
        );
        (finger, peer) = await holdInput(tester);
        await tester.pump(const Duration(milliseconds: 400));
        await shot('real-09-dark-listening-empty');
        capture.speak(4);
        peer.partial(0, '今天下午三点开会，记得带上资料');
        await settle(tester, 4);
        await tester.pump(const Duration(milliseconds: 420));
        await shot('real-10-dark-listening-text');
        await moveToTarget(tester, finger, cancelTarget);
        await tester.pump(const Duration(milliseconds: 260));
        await shot('real-11-dark-cancel-selected');
        await holdLongEnough(tester, finger);
        await settle(tester, 12);
        await finishUp(tester);
      },
    );
  });
}
