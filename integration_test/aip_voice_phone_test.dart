// 0.2.12 用户反馈 F：在真机（Pixel 4 XL）上跑语音输入浮层的模拟手势测试，并在关键状态由宿主机用
// `adb exec-out screencap -p` 截图（测试里 print `AIP_PHONE_SHOT <name>`，宿主机脚本
// aip-scratch/phone_shot_watcher.py 看到标记就截屏存到 review 目录的 device/ 下）。
//
// 不发任何真实请求：语音中转用内存里的假连接（AipAsrSession.debugConnector），账号用 FakeGateway，
// 麦克风权限用 debugAipMicrophonePermission 直接放行（不弹系统权限框），录音用假麦克风。
// 覆盖 5 个真机用例：
//   1. 按住空输入框 → 浮层出现，边说边出字（浅色 + 深色）；
//   2. 上滑「取消」松手 → 文字碎裂飘散，什么都不发；
//   3. 滑到「编辑」松手 → 转成文字留在输入框、不发送，可以接着改；
//   4. 松手发送 → “正在发送…” → “已发送”，文字发出、输入框清空；
//   5. 键盘弹出后按住说话会收起键盘、取消后不弹回；转横屏后输入栏胶囊按钮 32 → 28（反馈 B 的真机验证）。
import 'dart:async';
import 'dart:convert';
import 'dart:io' show WebSocket;
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_asr.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/models/chat_input_data.dart';
import 'package:Kelivo/core/providers/asr_provider.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/asr/asr_audio_capture.dart';
import 'package:Kelivo/features/chat/widgets/chat_surface.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/ios_tactile.dart';
import 'package:Kelivo/shared/widgets/snackbar.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../test/aip/fake_gateway.dart';
import '../test/support/business_test_harness.dart';

const _key = 'sk-claude-0123456789abcdef';

/// 假麦克风：测试自己决定什么时候“说话”。
class _FakeCapture implements AsrAudioCapture {
  bool started = false, stopped = false, cancelled = false, disposed = false;
  int starts = 0;
  StreamController<Uint8List>? _controller;
  int open = 0;
  int spoken = 0;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<Stream<Uint8List>> start({required int sampleRate}) async {
    started = true;
    starts++;
    open++;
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
    if (open > 0) open--;
    await _controller?.close();
  }

  @override
  Future<void> cancel() async {
    cancelled = true;
    if (open > 0) open--;
    await _controller?.close();
  }

  @override
  Future<void> dispose() async => disposed = true;
}

/// 内存里的“语音中转”这一头：记下 App 发来的东西，测试用它往回发事件（和 widget 测试同一套）。
class _Peer {
  final List<Map<String, dynamic>> texts = <Map<String, dynamic>>[];
  final List<int> frames = <int>[];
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

  void done(String reason) {
    _send({'type': 'done', 'reason': reason});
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

/// 真机上模拟一根手指。不走 `TestGesture`：那是“测试源”事件，LiveTestWidgetsFlutterBinding 会在
/// 屏幕上给每根按下的测试手指画一个橙色十字准星（截图里很难看）。这里把按下/移动/抬起当作
/// “设备事件”交给手势系统（配合 binding.shouldPropagateDevicePointerEvents = true，设备事件直接
/// 走正常的手势分发，不画准星）。坐标用逻辑 dp。
class _Finger {
  _Finger(this.tester, this.pointer);
  final WidgetTester tester;
  final int pointer;
  Offset _position = Offset.zero;
  bool _down = false;

  void _send(PointerEvent event) {
    tester.binding.handlePointerEventForSource(
      event,
      source: TestBindingEventSource.device,
    );
  }

  void down(Offset logical) {
    _position = logical;
    _down = true;
    _send(PointerDownEvent(
      pointer: pointer,
      position: _position,
      kind: PointerDeviceKind.touch,
      device: 7,
    ));
  }

  void moveTo(Offset logical) {
    if (!_down) return;
    final delta = logical - _position;
    _position = logical;
    _send(PointerMoveEvent(
      pointer: pointer,
      position: _position,
      delta: delta,
      kind: PointerDeviceKind.touch,
      device: 7,
    ));
  }

  Future<void> up() async {
    if (!_down) return;
    _down = false;
    _send(PointerUpEvent(
      pointer: pointer,
      position: _position,
      kind: PointerDeviceKind.touch,
      device: 7,
    ));
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  // 真机截图用：按住的手势走“设备事件”通道（见 [_Finger]），需要放行设备事件
  binding.shouldPropagateDevicePointerEvents = true;
  var pointerSeq = 7000;

  const seed = Color(0xFF4D5C92);
  final lightTheme = ThemeData(
    useMaterial3: true,
    colorScheme: ColorScheme.fromSeed(
      seedColor: seed,
    ).copyWith(primary: seed, onPrimary: Colors.white),
  );
  final darkTheme = ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: ColorScheme.fromSeed(
      seedColor: seed,
      brightness: Brightness.dark,
    ),
  );

  late _FakeCapture capture;
  late SettingsProvider settings;
  late AssistantProvider assistant;
  late AsrProvider asr;
  late TextEditingController text;
  late FocusNode focus;
  late List<ChatInputData> sent;
  late List<_Peer> peers;
  late ValueNotifier<ThemeData> theme;
  AipSession? previousSession;

  final holdLayer = find.byKey(const ValueKey('aip-hold-layer'));
  final panel = find.byKey(const ValueKey('aip-hold-panel'));
  final cancelTarget = find.byKey(const ValueKey('aip-hold-cancel'));
  final toTextTarget = find.byKey(const ValueKey('aip-hold-totext'));

  setUp(() {
    capture = _FakeCapture();
    peers = [];
    sent = [];
    theme = ValueNotifier<ThemeData>(lightTheme);
    AipAsrSession.debugConnector = (url, headers) async {
      final peer = _Peer();
      peers.add(peer);
      scheduleMicrotask(() => peer.ready());
      return peer.socket;
    };
    debugAipMicrophonePermission = () async => PermissionStatus.granted;
    ChatInputBar.debugHoldShatter = ChatInputBar.defaultHoldShatter;
    ChatInputBar.debugHoldDoneShow = ChatInputBar.defaultHoldDoneShow;
  });

  tearDown(() async {
    AipAsrSession.debugConnector = null;
    debugAipMicrophonePermission = null;
    ChatInputBar.debugHoldShatter = ChatInputBar.defaultHoldShatter;
    ChatInputBar.debugHoldDoneShow = ChatInputBar.defaultHoldDoneShow;
    if (previousSession != null) AipSession.instance = previousSession!;
    previousSession = null;
    await SystemChrome.setPreferredOrientations(const []);
  });

  /// 真机上是真实时间：每 100ms 推进一帧直到条件成立。
  Future<void> waitFor(
    WidgetTester tester,
    bool Function() cond, {
    String? reason,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (cond()) return;
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(cond(), isTrue, reason: reason);
  }

  /// 打印截图标记，保持当前画面几秒，等宿主机脚本用 adb 截屏。
  Future<void> shot(
    WidgetTester tester,
    String name, {
    Duration hold = const Duration(seconds: 4),
  }) async {
    // ignore: avoid_print
    print('AIP_PHONE_SHOT $name');
    final end = DateTime.now().add(hold);
    while (DateTime.now().isBefore(end)) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Widget backdrop(ThemeData t) {
    return Builder(
      builder: (context) {
        final cs = Theme.of(context).colorScheme;
        // 0.2.12 复评 P1-1：真机背景里的“已发送气泡”和 App 里真实用户气泡同色——直接调
        // chatSentBubbleColors（浅色主色 8% 叠页面底色 / 深色 15%）。之前这里自己写死 15%，
        // 导致真机截图里识别气泡（8%）比“已发送气泡”（15%）浅约 12/255，评审据此判了 P1-1。
        final sentColor = chatSentBubbleColors(context).background;
        Widget bubble(String s, {required bool mine, Key? key}) => Align(
          alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            key: key,
            margin: const EdgeInsets.symmetric(vertical: 6),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            constraints: const BoxConstraints(maxWidth: 290),
            decoration: BoxDecoration(
              color: mine ? sentColor : cs.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              s,
              style: TextStyle(color: cs.onSurface, fontSize: 15, height: 1.4),
            ),
          ),
        );
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 56, 16, 16),
          children: [
            bubble(
              '帮我排一下周末去杭州的两天行程，轻松一点，别太赶。',
              mine: true,
              key: const ValueKey('device-backdrop-mine'),
            ),
            bubble('好的，第一天上午先去西湖边走走，中午在湖滨吃个饭，下午去灵隐寺。第二天可以去龙井村喝茶，傍晚回市区。', mine: false),
            bubble('第二天下午想留点时间买点特产。', mine: true),
            bubble('没问题，龙井村回市区会路过河坊街，那边买特产很方便。', mine: false),
          ],
        );
      },
    );
  }

  /// 识别气泡（aip-hold-panel 子树里最内层带底色的 DecoratedBox）的最终底色。
  Color? voiceBubbleColor(WidgetTester tester) {
    BoxDecoration? last;
    for (final b in tester.widgetList<DecoratedBox>(
      find.descendant(of: panel, matching: find.byType(DecoratedBox)),
    )) {
      final d = b.decoration;
      if (d is BoxDecoration && d.color != null) last = d;
    }
    return last?.color;
  }

  /// 真机背景里“已发送气泡”的颜色。
  Color? backdropSentColor(WidgetTester tester) {
    final c = tester.widget<Container>(
      find.byKey(const ValueKey('device-backdrop-mine')),
    );
    return (c.decoration! as BoxDecoration).color;
  }

  /// 复评 P1-1 断言：识别气泡和已发送气泡同色，且都等于主题公式（浅色主色 8% / 深色 15% 叠页面底色）。
  void expectVoiceMatchesSent(WidgetTester tester, {required bool dark}) {
    final ctx = tester.element(panel);
    final cs = Theme.of(ctx).colorScheme;
    final expected = Color.alphaBlend(
      cs.primary.withValues(alpha: dark ? 0.15 : 0.08),
      cs.surface,
    );
    expect(backdropSentColor(tester), expected, reason: '已发送气泡 = 主题公式');
    expect(voiceBubbleColor(tester), expected, reason: '识别气泡 = 已发送气泡（色差 0）');
  }

  Future<void> open(WidgetTester tester) async {
    final gw = FakeGateway()..keyModels[_key] = ['claude-opus-5-5'];
    final session = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
    );
    await session.loginWithKeys([_key]);
    previousSession = AipSession.instance;
    AipSession.instance = session;
    settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    assistant = AssistantProvider(
      preferences: createBusinessTestPreferences(),
    );
    asr = AsrProvider(
      audioCaptureFactory: () => capture,
      cloudSessionStarter: (_) => AipAsrSession.open(appVersion: '0.2.12'),
    );
    text = TextEditingController();
    focus = FocusNode();
    addTearDown(settings.dispose);
    addTearDown(assistant.dispose);
    addTearDown(asr.dispose);
    addTearDown(text.dispose);
    addTearDown(focus.dispose);
    addTearDown(theme.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: settings),
          ChangeNotifierProvider.value(value: assistant),
        ],
        child: ValueListenableBuilder<ThemeData>(
          valueListenable: theme,
          builder: (context, t, _) => MaterialApp(
            locale: const Locale('zh'),
            theme: t,
            debugShowCheckedModeBanner: false,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) =>
                AppSnackBarOverlay(child: child ?? const SizedBox.shrink()),
            home: Scaffold(
              // 和 App 里一样：输入栏贴在底部、高度有上限（ChatInputBar 需要 hasBoundedHeight）
              body: Stack(
                children: [
                  Positioned.fill(child: backdrop(t)),
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: ChatInputBar(
                      controller: text,
                      focusNode: focus,
                      mediaController: ChatInputBarController(),
                      asrProvider: asr,
                      sendButtonTooltip: '发送',
                      onSend: (input) async {
                        sent.add(input);
                        return ChatInputSubmissionResult.sent;
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));
  }

  /// 在 [logical]（逻辑 dp）按下手指，返回一根 [_Finger]。
  _Finger pressAt(WidgetTester tester, Offset logical) {
    final f = _Finger(tester, pointerSeq++);
    f.down(logical);
    return f;
  }

  /// 按住空输入框，等浮层出现、连上假语音服务，并按住满 1 秒（不是“太短”）。
  Future<(_Finger, _Peer)> holdInput(WidgetTester tester) async {
    expect(holdLayer, findsOneWidget);
    final finger = pressAt(tester, tester.getCenter(holdLayer));
    await waitFor(
      tester,
      () => asr.isListening && panel.evaluate().isNotEmpty,
      reason: '按住后开始聆听、浮层出现',
    );
    expect(peers, isNotEmpty);
    // 从按下算满 1 秒以上
    await tester.pump(const Duration(milliseconds: 1050));
    return (finger, peers.last);
  }

  Future<void> moveToTarget(
    WidgetTester tester,
    _Finger finger,
    Finder target,
  ) async {
    finger.moveTo(tester.getCenter(target));
    await tester.pump(const Duration(milliseconds: 120));
  }

  String panelText(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const ValueKey('aip-hold-text'))).data!;

  /// 松手后第一帧可能还没从“录音中”切到“正在发送…”，状态字这时不在树里，返回 null 让 waitFor 继续等。
  String? panelStatus(WidgetTester tester) {
    final f = find.byKey(const ValueKey('aip-hold-status'));
    if (f.evaluate().isEmpty) return null;
    return tester.widget<Text>(f).data;
  }

  testWidgets('真机 1：按住空输入框 → 浮层出现，边说边出字（浅色 + 深色）', (tester) async {
    await open(tester);
    final (finger, peer) = await holdInput(tester);
    expect(find.text('松手 发送'), findsOneWidget);
    await shot(tester, 'device-01-listening-empty', hold: const Duration(seconds: 4));
    expectVoiceMatchesSent(tester, dark: false);

    capture.speak(5);
    peer.partial(0, '今天下午三点开会');
    await waitFor(tester, () => panelText(tester) == '今天下午三点开会');
    await shot(tester, 'device-02-listening-text', hold: const Duration(seconds: 4));

    // 上滑取消收尾
    await moveToTarget(tester, finger, cancelTarget);
    await finger.up();
    await waitFor(tester, () => panel.evaluate().isEmpty, reason: '取消后面板收起');
    expect(peer.got('cancel'), isTrue);
    expect(sent, isEmpty);
    expect(text.text, isEmpty);

    // 深色主题再来一次
    theme.value = darkTheme;
    await tester.pump(const Duration(milliseconds: 400));
    final (finger2, peer2) = await holdInput(tester);
    capture.speak(4);
    peer2.partial(0, '晚上一起吃饭');
    await waitFor(tester, () => panelText(tester) == '晚上一起吃饭');
    await shot(tester, 'device-03-dark-listening-text', hold: const Duration(seconds: 4));
    expectVoiceMatchesSent(tester, dark: true);
    await moveToTarget(tester, finger2, cancelTarget);
    await finger2.up();
    await waitFor(tester, () => panel.evaluate().isEmpty, reason: '深色取消后面板收起');
    expect(asr.isActive, isFalse);
  });

  testWidgets('真机 2：滑到「取消」松手 → 文字碎裂飘散，什么都不发', (tester) async {
    await open(tester);
    final (finger, peer) = await holdInput(tester);
    peer.partial(0, '这句说错了');
    await waitFor(tester, () => panelText(tester) == '这句说错了');

    await moveToTarget(tester, finger, cancelTarget);
    expect(find.text('松手 取消'), findsNWidgets(2), reason: '面板上 + 底部条上');
    await shot(tester, 'device-04-cancel-selected', hold: const Duration(seconds: 4));

    // 真机上碎裂只有 380ms，截屏来不及：这里临时放慢，拍完再还原（平时时长不变）
    ChatInputBar.debugHoldShatter = const Duration(milliseconds: 3500);
    await finger.up();
    await waitFor(
      tester,
      () => find.byKey(const ValueKey('aip-hold-shatter')).evaluate().isNotEmpty,
      reason: '取消松手后气泡里的字碎裂飘散',
      timeout: const Duration(seconds: 3),
    );
    await tester.pump(const Duration(milliseconds: 700));
    await shot(tester, 'device-05-cancel-shatter', hold: const Duration(seconds: 3));

    await waitFor(
      tester,
      () => panel.evaluate().isEmpty,
      reason: '碎裂结束后面板收掉',
      timeout: const Duration(seconds: 8),
    );
    ChatInputBar.debugHoldShatter = ChatInputBar.defaultHoldShatter;
    expect(find.byKey(const ValueKey('aip-hold-shatter')), findsNothing);
    expect(peer.got('cancel'), isTrue);
    expect(sent, isEmpty);
    expect(text.text, isEmpty);
    expect(asr.isActive, isFalse);
  });

  testWidgets('真机 3：滑到「编辑」松手 → 转成文字留在输入框、不发送，可以接着改', (tester) async {
    await open(tester);
    final (finger, peer) = await holdInput(tester);
    peer.partial(0, '先记下来，回头再改');
    await waitFor(tester, () => panelText(tester) == '先记下来，回头再改');

    await moveToTarget(tester, finger, toTextTarget);
    expect(find.text('松手 编辑'), findsNWidgets(2), reason: '面板上 + 底部条上');
    expect(find.textContaining('（不发送）'), findsNothing);
    await shot(tester, 'device-06-edit-selected', hold: const Duration(seconds: 4));

    ChatInputBar.debugHoldDoneShow = const Duration(milliseconds: 4000);
    await finger.up();
    await waitFor(tester, () => panelStatus(tester) == '正在转文字…');
    // 松手后先等尾音收完、剩余音频发完，再给服务端发 stop（真机上要几百毫秒）
    await waitFor(
      tester,
      () => peer.got('stop'),
      reason: '松手后把剩余音频发完并发 stop',
      timeout: const Duration(seconds: 5),
    );
    expect(sent, isEmpty, reason: '最后一句还没定稿，先等');
    peer.finalText(0, '先记下来，回头再改。');
    peer.done('stop');
    await waitFor(tester, () => panelStatus(tester) == '已转成文字');
    expect(sent, isEmpty);
    await shot(tester, 'device-07-edited', hold: const Duration(seconds: 4));

    await waitFor(
      tester,
      () => panel.evaluate().isEmpty,
      timeout: const Duration(seconds: 8),
    );
    expect(text.text, '先记下来，回头再改。');
    expect(asr.isActive, isFalse);

    // 文字进了输入框，可以接着改（直接改 controller，相当于键盘继续打字）
    text.value = const TextEditingValue(
      text: '先记下来，回头再改。带上充电宝',
      selection: TextSelection.collapsed(offset: 15),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('带上充电宝'), findsWidgets);
    expect(sent, isEmpty);
  });

  testWidgets('真机 4：按住说完松手 → 正在发送… → 已发送，文字发出、输入框清空', (tester) async {
    await open(tester);
    final (finger, peer) = await holdInput(tester);
    peer.partial(0, '明天上午九点见');
    await waitFor(tester, () => panelText(tester) == '明天上午九点见');

    ChatInputBar.debugHoldDoneShow = const Duration(milliseconds: 4000);
    await finger.up();
    await waitFor(tester, () => panelStatus(tester) == '正在发送…');
    await waitFor(
      tester,
      () => peer.got('stop'),
      reason: '松手后把剩余音频发完并发 stop',
      timeout: const Duration(seconds: 5),
    );
    expect(sent, isEmpty, reason: '最后一句还没定稿，先等');
    await shot(tester, 'device-08-sending', hold: const Duration(seconds: 4));

    peer.finalText(0, '明天上午九点见。');
    peer.done('stop');
    await waitFor(tester, () => sent.isNotEmpty && panelStatus(tester) == '已发送');
    expect(sent.single.text, '明天上午九点见。');
    await shot(tester, 'device-09-sent', hold: const Duration(seconds: 4));

    await waitFor(
      tester,
      () => panel.evaluate().isEmpty,
      timeout: const Duration(seconds: 8),
    );
    expect(text.text, isEmpty);
    expect(asr.isActive, isFalse);
  });

  testWidgets('真机 5：键盘弹出后按住说话会收起键盘、取消后不弹回；横屏输入栏按钮 32 → 28', (tester) async {
    await open(tester);
    // 弹出键盘
    focus.requestFocus();
    await SystemChannels.textInput.invokeMethod<void>('TextInput.show');
    await waitFor(
      tester,
      () => tester.view.viewInsets.bottom > 0,
      reason: '键盘弹出',
      timeout: const Duration(seconds: 6),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await shot(tester, 'device-10-keyboard-open', hold: const Duration(seconds: 4));

    // 按住说话：键盘收起
    final finger = pressAt(tester, tester.getCenter(holdLayer));
    await waitFor(
      tester,
      () => asr.isListening && panel.evaluate().isNotEmpty,
      reason: '按住后开始聆听、浮层出现',
    );
    await waitFor(
      tester,
      () => tester.view.viewInsets.bottom == 0,
      reason: '按住说话时键盘收起',
      timeout: const Duration(seconds: 4),
    );
    await tester.pump(const Duration(milliseconds: 1050));
    await shot(tester, 'device-11-keyboard-hidden-hold', hold: const Duration(seconds: 4));

    // 取消松手：键盘不弹回
    await moveToTarget(tester, finger, cancelTarget);
    await finger.up();
    await waitFor(tester, () => panel.evaluate().isEmpty, reason: '取消后面板收起');
    await tester.pump(const Duration(milliseconds: 700));
    expect(tester.view.viewInsets.bottom, 0, reason: '取消后键盘不弹回');
    expect(sent, isEmpty);
    expect(text.text, isEmpty);

    // 反馈 B：横屏输入栏更紧凑（竖屏 32 → 横屏 28）
    final add = find.descendant(
      of: find.byKey(const ValueKey('aip-capsule-add')),
      matching: find.byType(IosIconButton),
    );
    final send = find.ancestor(
      of: find.byKey(const ValueKey('send')),
      matching: find.byType(InkWell),
    );
    expect(tester.getSize(add), const Size(32, 32));
    expect(tester.getSize(send), const Size(32, 32));

    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
    ]);
    await waitFor(
      tester,
      () =>
          MediaQuery.orientationOf(tester.element(find.byType(ChatInputBar))) ==
          Orientation.landscape,
      reason: '转到横屏',
      timeout: const Duration(seconds: 12),
    );
    await tester.pump(const Duration(milliseconds: 800));
    expect(tester.getSize(add), const Size(28, 28));
    expect(tester.getSize(send), const Size(28, 28));
    await shot(tester, 'device-12-landscape-composer', hold: const Duration(seconds: 4));

    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
    ]);
    await waitFor(
      tester,
      () =>
          MediaQuery.orientationOf(tester.element(find.byType(ChatInputBar))) ==
          Orientation.portrait,
      reason: '转回竖屏',
      timeout: const Duration(seconds: 12),
    );
    expect(tester.getSize(add), const Size(32, 32));
  }, timeout: const Timeout(Duration(minutes: 4)));
}
