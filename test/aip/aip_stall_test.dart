// 连接卡死的处理（0.1.9）：lib/aip/aip_stall.dart。
//   - 连上后不再来数据：到点判失败（网络层量的，是“一个字节都没有”才算）；
//   - Dart → 原生的心跳、看门狗秒数；
//   - 完成通知在安卓上交给原生侧发（带锁屏用的通用标题）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/aip/aip_background.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/aip_stall.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/core/services/mobile_background.dart';
import 'package:Kelivo/core/services/network/dio_http_client.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('规则', () {
    tearDown(() {
      AipStall.debugIdleOverride = null;
      AipStall.debugWatchdogSeconds = null;
    });

    test('多久没数据判失败：Claude 3 分钟，其他流式和非流式 10 分钟', () {
      expect(AipStall.connect, const Duration(seconds: 60));
      expect(
        AipStall.idleFor(claude: true, stream: true),
        const Duration(minutes: 3),
      );
      expect(
        AipStall.idleFor(claude: false, stream: true),
        const Duration(minutes: 10),
      );
      expect(
        AipStall.idleFor(claude: true, stream: false),
        const Duration(minutes: 10),
      );
      // 看门狗必须明显长于心跳，否则会把正常的生成判成卡死
      expect(
        AipStall.watchdogSeconds,
        greaterThanOrEqualTo(AipStall.heartbeat.inSeconds * 3),
      );
    });

    test('认得出“连接卡死”类的错误，并换成人话', () {
      final options = RequestOptions(
        path: '/v1/messages',
        receiveTimeout: const Duration(minutes: 3),
        connectTimeout: const Duration(seconds: 60),
      );
      final idle = TransportClientException(
        DioException.receiveTimeout(
          timeout: const Duration(minutes: 3),
          requestOptions: options,
        ),
        Uri.parse('https://claude-gpt.cc/v1/messages'),
      );
      expect(AipStall.stallTypeOf(idle), DioExceptionType.receiveTimeout);
      expect(AipStall.describe(idle), contains('3 分钟没有收到新的回复内容'));
      expect(AipStall.describe(idle), contains('重新生成'));
      // 说明里不带地址、不带密钥
      expect(AipStall.describe(idle)!.contains('claude-gpt'), isFalse);

      final connect = DioException.connectionTimeout(
        timeout: const Duration(seconds: 60),
        requestOptions: options,
      );
      expect(AipStall.describe(connect), contains('连不上服务器（等了 60 秒）'));

      // 别的错误不归这里管
      expect(AipStall.describe(StateError('x')), isNull);
      expect(
        AipStall.describe(
          DioException.connectionError(requestOptions: options, reason: 'x'),
        ),
        isNull,
      );
      expect(AipStall.describe(null), isNull);
    });
  });

  group('请求', () {
    late FakeGateway gw;
    late HttpServer server;
    late http.Client fake;
    HttpOverrides? previous;
    var stalledClosed = Completer<void>();

    setUp(() async {
      gw = FakeGateway();
      fake = gw.client();
      stalledClosed = Completer<void>();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decodeStream(req);
        final res = req.response;
        if (req.uri.path == '/v1/messages') {
          // 把底层连接拿出来自己写：这样对面一关连接，这里就能知道
          //（HttpServer 在回复途中不读这条连接，发现不了对面已经关了）。
          final socket = await res.detachSocket(writeHeaders: false);
          void closed() {
            if (!stalledClosed.isCompleted) stalledClosed.complete();
          }

          socket.listen(
            (_) {},
            onDone: closed,
            onError: (Object _) => closed(),
            cancelOnError: true,
          );
          void send(String name, Map<String, dynamic> data) => socket.add(
            utf8.encode('event: $name\ndata: ${jsonEncode(data)}\n\n'),
          );
          socket.add(
            ascii.encode(
              'HTTP/1.1 200 OK\r\n'
              'content-type: text/event-stream; charset=utf-8\r\n'
              'cache-control: no-cache\r\n'
              'connection: close\r\n\r\n',
            ),
          );
          send('message_start', {
            'type': 'message_start',
            'message': {
              'id': 'msg_1',
              'type': 'message',
              'role': 'assistant',
              'model': 'claude-opus-5-5',
              'content': <dynamic>[],
              'usage': {'input_tokens': 5, 'output_tokens': 1},
            },
          });
          send('content_block_start', {
            'type': 'content_block_start',
            'index': 0,
            'content_block': {'type': 'text', 'text': ''},
          });
          send('content_block_delta', {
            'type': 'content_block_delta',
            'index': 0,
            'delta': {'type': 'text_delta', 'text': '只有这一句，'},
          });
          await socket.flush();
          // 之后不再发任何数据，也不关连接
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
    });

    tearDown(() async {
      AipStall.debugIdleOverride = null;
      AipNetworkGuard.debugGatewayConnector = null;
      HttpOverrides.global = previous;
      await server.close(force: true);
    });

    test('连上后收到一段就再没数据：到点以“没数据超时”失败，已收到的内容不丢，连接被放掉', () async {
      AipStall.debugIdleOverride = const Duration(seconds: 2);
      final session = AipSession(
        store: MemoryAipSecureStore(),
        deviceModel: () async => 'Pixel 9',
      );
      AipSession.instance = session;
      await session.login(gw.email, gw.password);
      final settings = SettingsProvider(
        (await createBusinessTestHarness()).preferences,
      );
      await settings.loaded;
      addTearDown(settings.dispose);
      await AipProviderSync.refresh(settings);

      final text = StringBuffer();
      Object? error;
      final sw = Stopwatch()..start();
      try {
        await for (final chunk in ChatApiService.sendMessageStream(
          config: settings.getProviderConfig('Claude'),
          modelId: 'claude-opus-5-5',
          messages: const [
            {'role': 'user', 'content': '你好'},
          ],
        )) {
          if (chunk is TextDelta) text.write(chunk.text);
        }
      } catch (e) {
        error = e;
      }
      expect(text.toString(), '只有这一句，');
      expect(error, isNotNull, reason: '不能一直等下去');
      expect(AipStall.stallTypeOf(error), DioExceptionType.receiveTimeout);
      expect(AipStall.describe(error), contains('没有收到新的回复内容'));
      // 2 秒的上限：不会提前，也不会拖很久
      expect(sw.elapsed, greaterThan(const Duration(milliseconds: 1800)));
      expect(sw.elapsed, lessThan(const Duration(seconds: 8)));
      // 客户端放掉了这条连接：服务端那头看到连接被关
      await stalledClosed.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => fail('卡死的连接没有被客户端关掉'),
      );
    });
  });

  group('心跳与完成通知（协调器）', () {
    const channel = MethodChannel('test.aip_stall');
    final calls = <MethodCall>[];

    setUp(() {
      calls.clear();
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

    int syncs() => calls.where((c) => c.method == 'sync').length;

    test('有回复在生成时每 45 秒向原生侧同步一次；都结束后停', () {
      fakeAsync((async) {
        late AppLocalizations l10n;
        AppLocalizations.delegate
            .load(const Locale('zh'))
            .then((v) => l10n = v);
        async.flushMicrotasks();
        final coordinator = MobileBackgroundCoordinator(
          channel: channel,
          platform: TargetPlatform.android,
          notificationSender: ({required conversationId, title, body}) async {},
        );
        coordinator.configure(AipBackground.defaults, l10n);
        async.flushMicrotasks();
        coordinator.start(
          id: 'a',
          conversationId: 'c-a',
          title: '周报',
          cancel: () async {},
        );
        async.flushMicrotasks();
        final atStart = syncs();
        // 看门狗秒数随快照带给原生侧
        final snap =
            calls.lastWhere((c) => c.method == 'sync').arguments as Map;
        expect(
          (snap['settings'] as Map)['watchdogSeconds'],
          AipStall.watchdogSeconds,
        );

        // 流上一个字都没来的 3 分钟里，原生侧照样每 45 秒收到一次同步
        async.elapse(const Duration(seconds: 180));
        expect(syncs() - atStart, 4);

        coordinator.finish('a', BackgroundTaskOutcome.completed);
        async.flushMicrotasks();
        final atEnd = syncs();
        async.elapse(const Duration(minutes: 5));
        expect(syncs(), atEnd, reason: '没有任务了就不再心跳');
        coordinator.dispose();
      });
    });

    test('安卓上完成通知交给原生侧：带会话标题，另给锁屏用的通用标题', () async {
      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      final coordinator = MobileBackgroundCoordinator(
        channel: channel,
        platform: TargetPlatform.android,
      );
      addTearDown(coordinator.dispose);
      await coordinator.configure(AipBackground.defaults, l10n);
      await coordinator.start(
        id: 'a',
        conversationId: 'c-a',
        title: '体检报告怎么看',
        cancel: () async {},
      );
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('a', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      final shown = calls.where((c) => c.method == 'showCompletion').toList();
      expect(shown, hasLength(1));
      final args = shown.single.arguments as Map;
      expect(args['conversationId'], 'c-a');
      expect(args['title'], '体检报告怎么看');
      expect(args['body'], '回复已完成');
      expect(args['publicTitle'], 'AI Pilot 对话');
      // 常驻通知的锁屏标题也是通用的
      final snap = calls.firstWhere((c) => c.method == 'sync').arguments as Map;
      expect((snap['labels'] as Map)['public'], 'AI Pilot 对话');

      // 人在应用里：不发
      calls.clear();
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await coordinator.start(
        id: 'b',
        conversationId: 'c-b',
        title: '另一个',
        cancel: () async {},
      );
      await coordinator.finish('b', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(calls.where((c) => c.method == 'showCompletion'), isEmpty);
    });
  });
}
