// 语音输入的协议层（0.2.0）：lib/aip/aip_asr.dart 对着本机的假语音中转。
// 用的是正式地址（wss://claude-gpt.cc/aip-asr/v1/stream），连接被改接到本机，网络白名单照常生效。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_asr.dart';
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_asr_server.dart';
import 'fake_gateway.dart';

const _key = 'sk-claude-0123456789abcdef';

String _cred() => _key;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeAsrServer server;
  Future<void> Function(FakeAsrConnection) script = (_) async {};

  setUp(() async {
    server = await FakeAsrServer.start((c) => script(c));
    server.install();
  });

  tearDown(() async {
    await server.close();
  });

  Future<AipAsrSession> open() =>
      AipAsrSession.open(credentialProvider: _cred, appVersion: '0.2.0');

  group('地址与凭证', () {
    test('地址只在一处，是我们自己的域名；握手带 Authorization，凭证不在地址里', () async {
      expect(AipConfig.asrUrl, 'wss://claude-gpt.cc/aip-asr/v1/stream');
      expect(AipAsrSession.endpoint.toString(), AipConfig.asrUrl);
      // 正式构建里联调用的两项永远是空的
      expect(AipConfig.debugAsrUrl, isEmpty);
      expect(AipConfig.debugAsrCredential, isEmpty);

      script = (c) async => c.ready();
      final session = await open();
      final c = await server.connection(0);
      expect(c.authorization, 'Bearer $_key');
      expect(c.path, '/aip-asr/v1/stream');
      expect(c.path.contains('sk-'), isFalse);
      final start = await c.text('start');
      expect(start, {
        'type': 'start',
        'v': 1,
        'format': 'pcm_s16le',
        'sample_rate': 16000,
        'channels': 1,
        'lang': 'auto',
        'client': {'app': 'aip-android', 'ver': '0.2.0'},
      });
      expect(session.maxSeconds, 60);
      expect(session.sid, 'test-sid');
      await session.cancel();
      // 只连过我们自己的域名
      expect(AipNetworkGuard.connectedHosts, contains(AipConfig.gatewayHost));
      expect(AipNetworkGuard.blockedHosts, isEmpty);
    });

    test('WebSocket 也走网络白名单：别的主机连不上，局域网地址在正式构建里也不放行', () async {
      for (final url in [
        'wss://dashscope.aliyuncs.com/api-ws/v1/inference/',
        'ws://192.168.1.100:8797/aip-asr/v1/stream',
        'wss://evil.example.com/aip-asr/v1/stream',
      ]) {
        await expectLater(
          AipAsrSession.open(
            credentialProvider: _cred,
            appVersion: 'x',
            url: Uri.parse(url),
          ),
          throwsA(
            isA<AipAsrException>().having((e) => e.code, 'code', 'network'),
          ),
          reason: url,
        );
      }
      expect(AipNetworkGuard.isAllowedHost('192.168.1.100'), isFalse);
      expect(
        AipNetworkGuard.blockedHosts,
        containsAll(['dashscope.aliyuncs.com', '192.168.1.100']),
      );
      expect(server.connections, isEmpty);
    });

    test('密钥登录：优先用 Claude 那把密钥；只登录了 GPT 密钥就用 GPT 那把', () async {
      final gw = FakeGateway();
      gw.keyModels['sk-claude-aaaaaaaaaaaaaaaa'] = ['claude-opus-5-5'];
      gw.keyModels['sk-openai-bbbbbbbbbbbbbbbb'] = ['gpt-6.1-sol'];
      final both = AipSession(
        store: MemoryAipSecureStore(),
        api: GatewayApi(client: gw.client()),
      );
      await both.loginWithKeys([
        'sk-claude-aaaaaaaaaaaaaaaa',
        'sk-openai-bbbbbbbbbbbbbbbb',
      ]);
      expect(
        AipAsrSession.credential(session: both),
        'sk-claude-aaaaaaaaaaaaaaaa',
      );
      final gptOnly = AipSession(
        store: MemoryAipSecureStore(),
        api: GatewayApi(client: gw.client()),
      );
      await gptOnly.loginWithKeys(['sk-openai-bbbbbbbbbbbbbbbb']);
      expect(
        AipAsrSession.credential(session: gptOnly),
        'sk-openai-bbbbbbbbbbbbbbbb',
      );
      expect(AipAsrSession.hasCredential(session: gptOnly), isTrue);

      // 真的连一次：握手带的就是 GPT 那把
      script = (c) async => c.ready();
      final session = await AipAsrSession.open(
        session: gptOnly,
        appVersion: '0.2.0',
      );
      expect(
        server.connections.single.authorization,
        'Bearer sk-openai-bbbbbbbbbbbbbbbb',
      );
      await session.cancel();
    });

    test('账号登录：用这台手机专用的 Claude 密钥（sk- 开头），不用登录令牌', () async {
      final gw = FakeGateway();
      final account = AipSession(
        store: MemoryAipSecureStore(),
        api: GatewayApi(client: gw.client()),
        deviceModel: () async => 'Pixel 9',
      );
      await account.login(gw.email, gw.password);
      final key = AipAsrSession.credential(session: account);
      expect(key, startsWith('sk-'));
      expect(key, account.keyFor(AipApp.claude));
      expect(key, isNot(startsWith('access-')));

      script = (c) async => c.ready();
      final refreshesBefore = gw.count('POST /api/v1/auth/refresh');
      final session = await AipAsrSession.open(
        session: account,
        appVersion: '0.2.0',
      );
      expect(server.connections, hasLength(1));
      expect(server.connections.single.authorization, 'Bearer $key');
      // 语音输入不碰登录令牌：不续、不带
      expect(gw.count('POST /api/v1/auth/refresh'), refreshesBefore);
      await session.cancel();
    });

    test('一把可用的密钥都没有：直接报 no_key（带说明），不连服务器', () async {
      // 没登录的会话：Claude、GPT 两把都是空的
      final none = AipSession(store: MemoryAipSecureStore());
      expect(AipAsrSession.credential(session: none), '');
      expect(AipAsrSession.hasCredential(session: none), isFalse);
      await expectLater(
        AipAsrSession.open(session: none, appVersion: '0.2.0'),
        throwsA(
          isA<AipAsrException>()
              .having((e) => e.code, 'code', 'no_key')
              .having((e) => e.message, 'message', contains('一把可用的都没有'))
              .having((e) => e.accessUnavailable, 'accessUnavailable', isFalse),
        ),
      );
      expect(server.connections, isEmpty);
    });

    test('密钥被拒：一条连接，直接报“密钥无效或已停用”', () async {
      script = (c) async => c.error('unauthorized', 4001);
      await expectLater(
        open(),
        throwsA(
          isA<AipAsrException>()
              .having((e) => e.code, 'code', 'unauthorized')
              .having((e) => e.message, 'message', contains('密钥无效或已停用')),
        ),
      );
      expect(server.connections, hasLength(1));
    });
  });

  group('音频与文字', () {
    Uint8List chunk(int bytes, [int fill = 1]) =>
        Uint8List.fromList(List<int>.filled(bytes, fill));

    test('录音出来 4096 字节一块，发出去重新拼成 6400 字节一帧；不等 ready 就发', () async {
      // 服务端一直不发 ready：音频照样发得出去
      script = (_) async {};
      final session = await open();
      final c = await server.connection(0);
      for (var i = 0; i < 5; i++) {
        await session.addPcm16(chunk(4096));
      }
      await c.until(() => c.frames.length == 3);
      expect(c.frames, [6400, 6400, 6400]);
      expect(c.texts.first['type'], 'start', reason: 'start 在音频之前');
      // 说完：剩下不满一帧的也要发出去（偶数字节），然后才是 stop
      c.ready();
      final finishing = session.finish();
      await c.text('stop');
      expect(c.frames, [6400, 6400, 6400, 5 * 4096 - 3 * 6400]);
      expect(c.frames.every((n) => n.isEven && n <= 32000), isTrue);
      await c.done('stop');
      expect(await finishing, '');
      expect(session.framesSent, 4);
      expect(session.bytesSent, 5 * 4096);
    });

    test('奇数字节的尾巴不发（协议要求偶数）', () async {
      script = (c) async => c.ready();
      final session = await open();
      final c = await server.connection(0);
      await session.addPcm16(chunk(1001));
      final finishing = session.finish();
      await c.text('stop');
      expect(c.frames, [1000]);
      await c.done('stop');
      await finishing;
    });

    test('边说边出字：partial 整句替换，final 定稿拼接；说完拿到全部文字', () async {
      final seen = <String>[];
      script = (c) async => c.ready();
      final session = await open();
      session.partialTranscripts.listen(seen.add);
      final c = await server.connection(0);
      c.partial(0, '你');
      c.partial(0, '你好');
      c.finalText(0, '你好，世界。');
      c.partial(1, '今天');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(seen, ['你', '你好', '你好，世界。', '你好，世界。今天']);
      expect(session.text, '你好，世界。今天');

      final finishing = session.finish();
      await c.text('stop');
      c.finalText(1, '今天天气不错。');
      await c.done('stop');
      expect(await finishing, '你好，世界。今天天气不错。');
      expect(seen.last, '你好，世界。今天天气不错。');
    });

    test('拼接：中文直接接，英文句子之间补空格', () {
      expect(AipAsrText.join('你好。', '今天'), '你好。今天');
      expect(
        AipAsrText.join('Hello world.', 'How are you'),
        'Hello world. How are you',
      );
      expect(AipAsrText.join('open', 'source'), 'open source');
      expect(AipAsrText.join('我用', 'Flutter'), '我用Flutter');
      expect(AipAsrText.join('', '你好'), '你好');
      expect(AipAsrText.join('你好', ''), '你好');
      expect(AipAsrText.join('Hello ', 'world'), 'Hello world');
    });

    test('不认识的事件和字段一律忽略（以后加 refined 等不破坏这一版）', () async {
      script = (c) async => c.ready();
      final session = await open();
      final c = await server.connection(0);
      c.send({'type': 'refined', 'text': '整段精修后的全文'});
      c.send({'type': 'config', 'whatever': 1});
      c.socket.add('这不是 JSON');
      c.socket.add([1, 2, 3]);
      c.send({'type': 'partial', 'seq': 1, 'sentence': 0, 'text': '在', 'x': 1});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(session.text, '在');
      expect(session.error, isNull);
      await session.cancel();
    });

    test('取消：发 cancel，不要结果', () async {
      script = (c) async => c.ready();
      final session = await open();
      final c = await server.connection(0);
      c.partial(0, '说到一半');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await session.cancel();
      await c.text('cancel');
      expect(c.texts.any((t) => t['type'] == 'stop'), isFalse);
      // 取消之后再来的音频不发
      final frames = c.frames.length;
      await session.addPcm16(chunk(6400));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(c.frames.length, frames);
    });

    test('说完后等不到 done（服务端没反应）：到点返回已经拿到的文字，不抛错', () async {
      script = (c) async => c.ready();
      final session = await open();
      final c = await server.connection(0);
      c.finalText(0, '第一句。');
      c.partial(1, '第二句说到一');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final sw = Stopwatch()..start();
      // 服务端收到 stop 后什么都不回
      final text = await session.finish();
      expect(text, '第一句。第二句说到一', reason: '用户已经看到的半句也算数');
      expect(sw.elapsed, greaterThan(const Duration(seconds: 7)));
      expect(sw.elapsed, lessThan(const Duration(seconds: 12)));
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  group('错误码（协议第 6 节）', () {
    const codes = <String, (int, String)>{
      'unauthorized': (4001, '重新登录'),
      'account_disabled': (4001, '停用'),
      'insufficient_balance': (4001, '充值或续费'),
      'access_denied': (4001, 'IP 限制'),
      'auth_unavailable': (1013, '稍后再试'),
      'service_off': (4010, '暂时关闭'),
      'not_enabled': (4010, '还没有对这个账号开放'),
      'busy': (1013, '人太多'),
      'already_active': (4003, '上一次语音输入还没结束'),
      'rate_limited': (4003, '太频繁'),
      'daily_quota': (4003, '明天再来'),
      'budget_exhausted': (4003, '明天再来'),
      'bad_request': (4002, '升级 App'),
      'unsupported_format': (4002, '升级 App'),
      'start_timeout': (4008, '再试一次'),
      'upstream': (1011, '再试一次'),
      'server_shutdown': (4011, '正在重启'),
      'internal': (1011, '再试一次'),
    };

    for (final entry in codes.entries) {
      test('开始就被拒：${entry.key}', () async {
        script = (c) async => c.error(entry.key, entry.value.$1);
        Object? thrown;
        try {
          await open();
        } catch (e) {
          thrown = e;
        }
        expect(thrown, isA<AipAsrException>());
        final e = thrown! as AipAsrException;
        expect(e.code, entry.key);
        expect(e.message, contains(entry.value.$2));
        // 给用户看的是我们自己的中文，不是服务端原文，也不带错误码
        expect(e.message.contains('服务端给的说明'), isFalse);
        expect(e.message.contains(entry.key), isFalse);
        expect(server.connections, hasLength(1));
      });
    }

    test('每个码都有文案；任务里点名的 feature_off 也有；认不出的码用服务端给的说明', () {
      for (final code in [
        ...codes.keys,
        'feature_off',
        'network',
        'disconnected',
        'timeout',
        'unavailable',
        'no_key',
      ]) {
        final text = AipAsrText.error(code, serverMessage: '服务端原文');
        expect(text, isNot('服务端原文'), reason: code);
        expect(text.trim(), isNotEmpty);
      }
      expect(
        AipAsrText.error('brand_new_code', serverMessage: '以后新加的说明。'),
        '以后新加的说明。',
      );
      expect(AipAsrText.error('brand_new_code'), contains('出错了'));
    });

    test('rate_limited 带等待时间：按秒、分钟、小时说', () {
      expect(
        AipAsrText.error('rate_limited', retryAfter: 45),
        contains('45 秒后'),
      );
      expect(
        AipAsrText.error('rate_limited', retryAfter: 900),
        contains('15 分钟后'),
      );
      expect(
        AipAsrText.error('rate_limited', retryAfter: 31044),
        contains('9 小时后'),
      );
      expect(AipAsrText.error('rate_limited'), contains('请稍后再试'));
    });

    test('服务暂时关闭和网络繁忙可以区分', () async {
      script = (c) async => c.error('busy', 1013);
      await expectLater(
        open(),
        throwsA(
          isA<AipAsrException>().having(
            (e) => e.accessUnavailable,
            'access',
            false,
          ),
        ),
      );
      script = (c) async => c.error('service_off', 4010);
      await expectLater(
        open(),
        throwsA(
          isA<AipAsrException>().having(
            (e) => e.accessUnavailable,
            'access',
            true,
          ),
        ),
      );
    });

    test('连上了但服务器没按 WebSocket 接（503 连接数已满、502、404、还没上线时的 200）：'
        '说“暂时不可用”，不让人去检查网络', () async {
      for (final status in [503, 502, 404, 200]) {
        server.handshakeStatus = status;
        await expectLater(
          open(),
          throwsA(
            isA<AipAsrException>()
                .having((e) => e.code, 'code', 'unavailable')
                .having((e) => e.message, 'message', contains('暂时不可用'))
                .having((e) => e.message, 'message', isNot(contains('检查网络'))),
          ),
          reason: '$status',
        );
      }
    });

    test('根本连不上（对面没有服务在听）：说“连不上，请检查网络”', () async {
      // 找一个没人在听的本机端口
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      AipNetworkGuard.debugGatewayConnector = (url) =>
          Socket.startConnect(InternetAddress.loopbackIPv4, port);
      await expectLater(
        open(),
        throwsA(
          isA<AipAsrException>()
              .having((e) => e.code, 'code', 'network')
              .having((e) => e.message, 'message', contains('检查网络')),
        ),
      );
    });

    test('说到一半出错（upstream）：错误经文字流交出来，已经识别的文字还在', () async {
      script = (c) async => c.ready();
      final session = await open();
      final errors = <Object>[];
      session.partialTranscripts.listen((_) {}, onError: errors.add);
      final c = await server.connection(0);
      c.finalText(0, '前面说的都还在。');
      c.partial(1, '后半');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await c.error('upstream', 1011);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(errors.single, isA<AipAsrException>());
      expect((errors.single as AipAsrException).code, 'upstream');
      expect(session.text, '前面说的都还在。后半');
    });

    test('说到一半断线（没有 done 也没有 error）：报“连接断开”，文字还在', () async {
      script = (c) async => c.ready();
      final session = await open();
      final errors = <Object>[];
      session.partialTranscripts.listen((_) {}, onError: errors.add);
      final c = await server.connection(0);
      c.finalText(0, '说了一句。');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // 连接直接没了：没有 done，也没有 error
      await c.close(1001);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect((errors.single as AipAsrException).code, 'disconnected');
      expect((errors.single as AipAsrException).message, contains('断开'));
      expect(session.text, '说了一句。');
    });

    test('连接“悄悄”断了（对面不再有任何回应，也没有关连接）：探不到就报“连接断开”，文字还在', () async {
      // 一个只完成握手、发一条 ready 和一句话、之后对什么都不回应的服务（连 WebSocket 的 ping 也不回）：
      // 模拟手机走出 Wi-Fi、切换网络——这时连接不会自己报错
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(silent.close);
      List<int> textFrame(String text) {
        final payload = utf8.encode(text);
        return [
          0x81,
          if (payload.length < 126)
            payload.length
          else ...[
            126,
            payload.length >> 8,
            payload.length & 0xff,
          ],
          ...payload,
        ];
      }

      final accepted = <Socket>[];
      silent.listen((socket) {
        accepted.add(socket);
        final head = BytesBuilder();
        var upgraded = false;
        socket.listen((data) {
          if (upgraded) return;
          head.add(data);
          final request = latin1.decode(head.toBytes());
          if (!request.contains('\r\n\r\n')) return;
          upgraded = true;
          final key = RegExp(
            r'sec-websocket-key: *(\S+)',
            caseSensitive: false,
          ).firstMatch(request)!.group(1)!;
          final accept = base64.encode(
            sha1
                .convert(
                  latin1.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'),
                )
                .bytes,
          );
          socket.add(
            latin1.encode(
              'HTTP/1.1 101 Switching Protocols\r\n'
              'Upgrade: websocket\r\n'
              'Connection: Upgrade\r\n'
              'Sec-WebSocket-Accept: $accept\r\n\r\n',
            ),
          );
          socket.add(
            textFrame('{"type":"ready","v":1,"sid":"s","max_seconds":60}'),
          );
          socket.add(
            textFrame('{"type":"final","seq":1,"sentence":0,"text":"说了一句。"}'),
          );
        }, onError: (Object _) {});
      });
      addTearDown(() {
        for (final s in accepted) {
          s.destroy();
        }
      });
      AipNetworkGuard.debugGatewayConnector = (url) =>
          Socket.startConnect(InternetAddress.loopbackIPv4, silent.port);
      AipAsrSession.debugPingInterval = const Duration(milliseconds: 300);
      addTearDown(() => AipAsrSession.debugPingInterval = null);

      final session = await open();
      expect(session.sid, 's');
      final errors = <Object>[];
      session.partialTranscripts.listen((_) {}, onError: errors.add);
      final sw = Stopwatch()..start();
      await session.addPcm16(Uint8List(6400));
      while (errors.isEmpty && sw.elapsed < const Duration(seconds: 12)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(errors, hasLength(1), reason: '悄悄断线也要被发现');
      expect((errors.single as AipAsrException).code, 'disconnected');
      expect((errors.single as AipAsrException).message, contains('断开'));
      expect(session.text, '说了一句。');
      // 探一次 0.3 秒 + 等回应 0.3 秒 + 系统关连接时等对面 5 秒
      expect(sw.elapsed, lessThan(const Duration(seconds: 9)));
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  group('服务端自动结束（不是出错）', () {
    const reasons = {
      'max_duration': '时长上限',
      'daily_quota': '已经用完',
      'budget_exhausted': '已经用完',
      'idle': '没有收到声音',
    };
    for (final entry in reasons.entries) {
      test('done{${entry.key}}：给一句说明，已经识别的文字照样有效', () async {
        script = (c) async => c.ready();
        final session = await open();
        final errors = <Object>[];
        session.partialTranscripts.listen((_) {}, onError: errors.add);
        final c = await server.connection(0);
        c.finalText(0, '然后我们再');
        await c.done(entry.key, message: '服务端的说明');
        final notice = await session.autoEnded.timeout(
          const Duration(seconds: 3),
        );
        expect(notice.reason, entry.key);
        expect(notice.message, contains(entry.value));
        expect(errors, isEmpty, reason: '自动结束不是出错');
        expect(session.text, '然后我们再');
      });
    }

    test('以后新加的结束原因：用服务端给的说明；ended 不提示', () async {
      expect(
        AipAsrText.done('some_new_reason', serverMessage: '新原因的说明。'),
        '新原因的说明。',
      );
      expect(AipAsrText.done('ended'), '');
      expect(AipAsrText.done('stop'), '');
    });

    test('我们自己发 stop 之后的 done 不算自动结束', () async {
      script = (c) async => c.ready();
      final session = await open();
      final c = await server.connection(0);
      var auto = false;
      unawaited(session.autoEnded.then((_) => auto = true));
      final finishing = session.finish();
      await c.text('stop');
      await c.done('stop');
      await finishing;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(auto, isFalse);
    });
  });
}
