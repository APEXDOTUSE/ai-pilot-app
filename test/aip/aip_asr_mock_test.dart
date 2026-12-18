// 语音输入对着“真的” mock 服务端（C:\dev\aip-asr 的 tools/dev.mjs：假网关 + 语音中转 + mock 识别后端）。
// 每组用例起一个 node 进程（只听本机回环的临时端口），App 这边用正式地址，连接被改接过去。
// 机器上没有 node 或没有那个目录时整组跳过（并写明原因）。目录可用环境变量 AIP_ASR_DIR 指定。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_asr.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:flutter_test/flutter_test.dart';

final String _dir =
    Platform.environment['AIP_ASR_DIR'] ?? r'C:\dev\aip-asr';

String _key(String letter) => 'sk-${letter * 40}';

Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

class _Mock {
  _Mock(this.process, this.port, this.logs);
  final Process process;
  final int port;

  /// 服务端的日志（一行一条 JSON）。
  final List<String> logs;

  static Future<_Mock> start([Map<String, String> env = const {}]) async {
    final port = await _freePort();
    final gateway = await _freePort();
    final process = await Process.start(
      'node',
      ['tools/dev.mjs'],
      workingDirectory: _dir,
      environment: {
        'ASR_PORT': '$port',
        'ASR_BIND': '127.0.0.1',
        'FAKE_SUB2API_PORT': '$gateway',
        // 出字快一点，用例跑得快
        'ASR_MOCK_CHAR_MS': '40',
        ...env,
      },
    );
    final ready = Completer<void>();
    final logs = <String>[];
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (line.contains('ws://') && !ready.isCompleted) ready.complete();
        });
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(logs.add);
    unawaited(
      process.exitCode.then((code) {
        if (!ready.isCompleted) {
          ready.completeError(StateError('mock 服务端没起来（退出码 $code）'));
        }
      }),
    );
    await ready.future.timeout(const Duration(seconds: 20));
    AipNetworkGuard.debugGatewayConnector = (url) =>
        Socket.startConnect(InternetAddress.loopbackIPv4, port);
    return _Mock(process, port, logs);
  }

  Future<void> stop() async {
    AipNetworkGuard.debugGatewayConnector = null;
    process.kill();
    await process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () => -1,
    );
  }

  /// 服务端在第 [from] 行日志之后记的那条 session_end（每条连接结束时记一条）。
  Future<Map<String, dynamic>> sessionEnd({int from = 0}) async {
    for (var i = 0; i < 50; i++) {
      for (final line in logs.skip(from)) {
        if (line.contains('"session_end"')) {
          return jsonDecode(line) as Map<String, dynamic>;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw StateError('服务端没有记 session_end：$logs');
  }
}

/// 按录音的实际速度说 [ms] 毫秒（每 128 毫秒一块 4096 字节，和真的录音组件一样）。
Future<void> _speak(AipAsrSession session, int ms) async {
  final chunk = Uint8List(4096);
  for (var sent = 0; sent < ms; sent += 128) {
    await session.addPcm16(chunk);
    await Future<void>.delayed(const Duration(milliseconds: 128));
  }
}

void main() {
  final hasNode = () {
    try {
      return Process.runSync('node', ['--version']).exitCode == 0;
    } catch (_) {
      return false;
    }
  }();
  final available = hasNode && File('$_dir/tools/dev.mjs').existsSync();
  final skip = available ? null : '这台机器上没有 node 或没有 $_dir（mock 服务端），跳过';

  HttpOverrides? previous;
  setUpAll(() {
    previous = HttpOverrides.current;
    HttpOverrides.global = AipHttpOverrides();
  });
  tearDownAll(() => HttpOverrides.global = previous);
  setUp(() {
    AipNetworkGuard.blockedHosts.clear();
  });

  Future<AipAsrSession> open(String credential) => AipAsrSession.open(
    credentialProvider: () => credential,
    appVersion: '0.2.0',
  );

  group('正常使用', () {
    late _Mock mock;
    setUpAll(() async {
      if (available) mock = await _Mock.start();
    });
    tearDownAll(() async {
      if (available) await mock.stop();
    });

    test('连上、边说边出字、说完定稿：文字只增不乱，服务端收到的帧都是 6400 字节', () async {
      final mark = mock.logs.length;
      final session = await open(_key('a'));
      expect(session.sid, isNotNull, reason: '开始时就等到了 ready');
      expect(session.maxSeconds, 60);
      final seen = <String>[];
      session.partialTranscripts.listen(seen.add);
      await _speak(session, 2600);
      expect(seen, isNotEmpty, reason: '说话的过程中就有字出来');
      // mock 是逐字吐的：每一条都比上一条长或相等，前面的字不会变
      for (var i = 1; i < seen.length; i++) {
        expect(seen[i].length, greaterThanOrEqualTo(seen[i - 1].length));
      }
      final during = seen.last;
      final text = await session.finish();
      expect(text, isNotEmpty);
      expect(text.startsWith(during) || during.startsWith(text), isTrue);
      expect(session.error, isNull);

      // 服务端自己记的：正常结束、收到的帧数和字节数与我们发的一致、没有内容只有计数
      final end = await mock.sessionEnd(from: mark);
      expect(end['result'], 'stop');
      // 服务端收下的音频时长 = 我们发出去的字节数（16 kHz、16 位：每毫秒 32 字节），一个字节不少
      expect(end['audio_ms'], session.bytesSent ~/ 32);
      // 它的帧数把 start / stop 两条文本消息也算在内
      expect(end['in_frames'], session.framesSent + 2);
      // 4096 字节一块送进来，发出去的是 6400 一帧（最后一帧是剩下的）
      expect(session.framesSent, (session.bytesSent / 6400).ceil());
      expect(AipNetworkGuard.blockedHosts, isEmpty);
    }, skip: skip);

    test('取消：不要结果，服务端按取消收尾', () async {
      final mark = mock.logs.length;
      final session = await open(_key('b'));
      await _speak(session, 700);
      await session.cancel();
      final end = await mock.sessionEnd(from: mark);
      expect(end['result'], 'cancel');
    }, skip: skip);

    test('假网关的各种拒绝 → 各自的错误码和中文说明', () async {
      const cases = <String, (String, String)>{
        'z': ('insufficient_balance', '充值或续费'),
        'i': ('account_disabled', '停用'),
        'n': ('access_denied', 'IP 限制'),
        'r': ('rate_limited', '60 秒后'),
        'o': ('auth_unavailable', '稍后再试'),
        'x': ('unauthorized', '重新登录'),
      };
      for (final entry in cases.entries) {
        Object? thrown;
        try {
          await open(_key(entry.key));
        } catch (e) {
          thrown = e;
        }
        expect(thrown, isA<AipAsrException>(), reason: entry.key);
        final e = thrown! as AipAsrException;
        expect(e.code, entry.value.$1, reason: entry.key);
        expect(e.message, contains(entry.value.$2), reason: entry.key);
      }
    }, skip: skip);

    test('同一把密钥已经有一路在进行：第二路被拒（already_active）', () async {
      final first = await open(_key('c'));
      await _speak(first, 300);
      await expectLater(
        open(_key('c')),
        throwsA(
          isA<AipAsrException>().having(
            (e) => e.code,
            'code',
            'already_active',
          ),
        ),
      );
      await first.cancel();
    }, skip: skip);

    test('说到一半服务端没了（断线）：报“连接断开”，已经出来的字还在', () async {
      final own = await _Mock.start();
      addTearDown(() async {
        await own.stop();
        // 换回这一组共用的那个服务
        AipNetworkGuard.debugGatewayConnector = (url) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, mock.port);
      });
      final session = await open(_key('d'));
      final errors = <Object>[];
      session.partialTranscripts.listen((_) {}, onError: errors.add);
      await _speak(session, 1200);
      final before = session.text;
      expect(before, isNotEmpty);
      own.process.kill(ProcessSignal.sigkill);
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(errors, hasLength(1));
      final e = errors.single as AipAsrException;
      // 进程被直接杀掉：没有 done 也没有 error
      expect(e.code, anyOf('disconnected', 'server_shutdown'));
      // 断线前可能又多出来一两个字；之前出来的一个都不少
      expect(session.text.startsWith(before), isTrue);
    }, skip: skip);
  });

  group('各种上限和开关（每条起一个带不同设置的服务端）', () {
    test('单次时长到上限：自动结束，带说明，文字保留', () async {
      final mock = await _Mock.start({'ASR_MAX_SESSION_S': '2'});
      addTearDown(mock.stop);
      final session = await open(_key('a'));
      expect(session.maxSeconds, 2);
      unawaited(_speak(session, 4000));
      final notice = await session.autoEnded.timeout(
        const Duration(seconds: 8),
      );
      expect(notice.reason, 'max_duration');
      expect(notice.message, contains('时长上限'));
      expect(session.text, isNotEmpty);
      expect(session.error, isNull);
    }, skip: skip);

    test('一直不发声音：10 秒后自动结束（这里把服务端的等待改成 1 秒）', () async {
      final mock = await _Mock.start({'ASR_LIMIT_IDLE_MS': '1000'});
      addTearDown(mock.stop);
      final session = await open(_key('a'));
      await _speak(session, 400);
      final notice = await session.autoEnded.timeout(
        const Duration(seconds: 8),
      );
      expect(notice.reason, 'idle');
      expect(notice.message, contains('没有收到声音'));
    }, skip: skip);

    test('识别服务说到一半出错（upstream）：报错，文字保留', () async {
      final mock = await _Mock.start({'ASR_MOCK_FAIL_AFTER_MS': '900'});
      addTearDown(mock.stop);
      final session = await open(_key('a'));
      final errors = <Object>[];
      session.partialTranscripts.listen((_) {}, onError: errors.add);
      await _speak(session, 2000);
      expect(errors, hasLength(1));
      expect((errors.single as AipAsrException).code, 'upstream');
      expect(session.text, isNotEmpty);
    }, skip: skip);

    test('平台整体关闭（service_off）：提示暂时关闭', () async {
      final mock = await _Mock.start({'ASR_ENABLED': 'off'});
      addTearDown(mock.stop);
      await expectLater(
        open(_key('a')),
        throwsA(
          isA<AipAsrException>()
              .having((e) => e.code, 'code', 'service_off')
              .having((e) => e.message, 'message', contains('暂时关闭')),
        ),
      );
    }, skip: skip);

    test('不在灰度名单（not_enabled）', () async {
      final mock = await _Mock.start({'ASR_ALLOW': 'u:1'});
      addTearDown(mock.stop);
      await expectLater(
        open(_key('a')),
        throwsA(
          isA<AipAsrException>().having((e) => e.code, 'code', 'not_enabled'),
        ),
      );
    }, skip: skip);

    test('今天的个人额度已经用完（daily_quota）、平台总预算用完（budget_exhausted）：开始就被拒', () async {
      for (final (env, code) in [
        ('ASR_KEY_DAILY_MIN', 'daily_quota'),
        ('ASR_GLOBAL_DAILY_MIN', 'budget_exhausted'),
      ]) {
        final mock = await _Mock.start({env: '0'});
        Object? thrown;
        try {
          await open(_key('a'));
        } catch (e) {
          thrown = e;
        }
        await mock.stop();
        expect(thrown, isA<AipAsrException>(), reason: code);
        expect((thrown! as AipAsrException).code, code);
        expect((thrown as AipAsrException).message, contains('明天再来'));
      }
    }, skip: skip);

    test('平台同时使用的人数到上限（busy）', () async {
      final mock = await _Mock.start({'ASR_MAX_SESSIONS': '1'});
      addTearDown(mock.stop);
      final first = await open(_key('a'));
      await _speak(first, 300);
      await expectLater(
        open(_key('b')),
        throwsA(
          isA<AipAsrException>()
              .having((e) => e.code, 'code', 'busy')
              .having((e) => e.message, 'message', contains('人太多')),
        ),
      );
      await first.cancel();
    }, skip: skip);
  });
}
