// 0.2.5 按住说话“按下就开始录”：
//   上半：AsrPrecapture 本身（存、交出、丢、上限）；
//   下半：本机起一个假的语音服务（真的 WebSocket，连上后过一会儿才 ready，模拟连接 + 验证密钥），
//        用“按固定节奏出声”的假麦克风模拟“手指一碰到就开口”，量从按下那一刻算丢了多少毫秒：
//        0.2.4 的做法（确认按住后才连、连上才开麦克风） vs 0.2.5（按下就录、存在本机）。
//   不连真的语音服务。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_asr.dart';
import 'package:Kelivo/aip/aip_precapture.dart';
import 'package:Kelivo/core/providers/asr_provider.dart';
import 'package:Kelivo/core/services/asr/asr_audio_capture.dart';
import 'package:Kelivo/core/services/asr/cloud_asr_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假麦克风（上半用）：测试自己决定什么时候出声。
class _Mic implements AsrAudioCapture {
  bool started = false, stopped = false, cancelled = false, disposed = false;
  Completer<void>? startGate;
  StreamController<Uint8List>? controller;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<Stream<Uint8List>> start({required int sampleRate}) async {
    final gate = startGate;
    if (gate != null) await gate.future;
    started = true;
    return (controller = StreamController<Uint8List>()).stream;
  }

  void emit(int value, [int length = 4096]) =>
      controller!.add(Uint8List(length)..fillRange(0, length, value));

  @override
  Future<void> stop() async {
    stopped = true;
    await controller?.close();
  }

  @override
  Future<void> cancel() async {
    cancelled = true;
    await controller?.close();
  }

  @override
  Future<void> dispose() async => disposed = true;
}

/// “外面的声音”：从 [t0]（手指按下、同时开口）起每 128 毫秒出一块 4096 字节（2048 个采样），
/// 每块前 4 个字节写上它的序号。麦克风只收得到它开着的时候出的那些块。
class _World {
  _World() : t0 = DateTime.now() {
    // 按墙上时钟出：机器忙、计时器晚到时一次补齐该出的块，时间线不会被拉慢
    _timer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      final due =
          DateTime.now().difference(t0).inMilliseconds ~/ chunk.inMilliseconds;
      while (_index < due) {
        final bytes = Uint8List(4096);
        ByteData.sublistView(bytes).setUint32(0, _index++, Endian.little);
        for (final mic in List.of(_listening)) {
          mic._hear(bytes);
        }
      }
    });
  }

  static const Duration chunk = Duration(milliseconds: 128);
  final DateTime t0;
  late final Timer _timer;
  int _index = 0;
  final Set<_WorldMic> _listening = <_WorldMic>{};

  void close() => _timer.cancel();
}

/// 接在 [_World] 上的麦克风：start 之后才听得到（开麦克风的硬件时间不在这里模拟，见 REPORT）。
class _WorldMic implements AsrAudioCapture {
  _WorldMic(this.world);
  final _World world;
  StreamController<Uint8List>? _out;

  void _hear(Uint8List bytes) {
    final out = _out;
    if (out != null && !out.isClosed) out.add(bytes);
  }

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<Stream<Uint8List>> start({required int sampleRate}) async {
    final out = _out = StreamController<Uint8List>();
    world._listening.add(this);
    return out.stream;
  }

  Future<void> _close() async {
    world._listening.remove(this);
    await _out?.close();
  }

  @override
  Future<void> stop() => _close();

  @override
  Future<void> cancel() => _close();

  @override
  Future<void> dispose() => _close();
}

/// 本机的假语音服务：收到 start 后等 [readyDelay] 才回 ready；收到 stop 回 final + done。
class _LocalAsr {
  _LocalAsr(this.readyDelay);
  final Duration readyDelay;
  late HttpServer _server;
  final BytesBuilder audio = BytesBuilder();
  final Completer<void> stopped = Completer<void>();

  Uri get url => Uri.parse('ws://127.0.0.1:${_server.port}/aip-asr/v1/stream');

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((data) {
        if (data is List<int>) {
          audio.add(data);
          return;
        }
        final event = jsonDecode(data as String) as Map<String, dynamic>;
        switch (event['type']) {
          case 'start':
            Timer(readyDelay, () {
              ws.add(
                jsonEncode({
                  'type': 'ready',
                  'v': 1,
                  'sid': 'local',
                  'max_seconds': 60,
                  'quota_left_seconds': 3600,
                }),
              );
            });
          case 'stop':
            ws.add(
              jsonEncode({
                'type': 'final',
                'seq': 1,
                'sentence': 0,
                'text': '好。',
              }),
            );
            ws.add(jsonEncode({'type': 'done', 'reason': 'stop'}));
            if (!stopped.isCompleted) stopped.complete();
            unawaited(ws.close(1000));
        }
      });
    });
  }

  /// 服务收到的音频：第一块是从按下起第几块、中间有没有断。
  ({int first, int count, bool contiguous}) received() {
    final bytes = audio.toBytes();
    final count = bytes.length ~/ 4096;
    if (count == 0) return (first: -1, count: 0, contiguous: false);
    final data = ByteData.sublistView(bytes);
    final first = data.getUint32(0, Endian.little);
    var contiguous = true;
    for (var i = 1; i < count; i++) {
      if (data.getUint32(i * 4096, Endian.little) != first + i) {
        contiguous = false;
      }
    }
    return (first: first, count: count, contiguous: contiguous);
  }

  Future<void> close() => _server.close(force: true);
}

/// 假的中转这一头：记下每块送到的时间，检查有没有超过“已送音频时长 ≤ 已过时间 + burst”。
class _PacedCloud implements CloudAsrSession {
  _PacedCloud({this.burst = const Duration(milliseconds: 400), this.onFrame});
  final Duration burst;
  final void Function(_PacedCloud cloud, int index)? onFrame;
  /// 中转从连接建立（收到 start）开始计时；测试里连接慢时由 starter 改成返回那一刻。
  DateTime started = DateTime.now();
  final List<int> framesMs = <int>[];
  final List<int> elapsedMs = <int>[];
  bool cancelled = false;
  int sentMs = 0;
  int? worstAheadMs;

  @override
  Stream<String> get partialTranscripts => const Stream.empty();

  @override
  Future<void> addPcm16(Uint8List chunk) async {
    final elapsed = DateTime.now().difference(started).inMilliseconds;
    final ahead = sentMs - elapsed;
    if (worstAheadMs == null || ahead > worstAheadMs!) worstAheadMs = ahead;
    framesMs.add(sentMs);
    elapsedMs.add(elapsed);
    sentMs += chunk.length * 1000 ~/ 32000;
    onFrame?.call(this, framesMs.length - 1);
  }

  @override
  Future<String> finish() async => '好了。';

  @override
  Future<void> cancel() async => cancelled = true;
}


void main() {
  group('AsrPrecapture', () {
    test('按下就开始录；交出去时先放存着的，再接实时的，顺序不乱', () async {
      final mic = _Mic();
      final early = AsrPrecapture(mic, sampleRate: 16000);
      await pumpEventQueue();
      expect(mic.started, isTrue);
      mic.emit(1);
      mic.emit(2);
      await pumpEventQueue();
      expect(early.bufferedBytes, 8192);
      final got = <int>[];
      final done = Completer<void>();
      (await early.start(
        sampleRate: 16000,
      )).listen((c) => got.add(c.first), onDone: done.complete);
      mic.emit(3);
      await pumpEventQueue();
      expect(got, [1, 2, 3]);
      expect(early.handedOff, isTrue);
      await early.stop();
      await done.future;
      expect(mic.stopped, isTrue);
      await early.dispose();
      expect(mic.disposed, isTrue);
    });

    test('丢掉：存着的清空、麦克风关掉，之后不能再交出去', () async {
      final mic = _Mic();
      final early = AsrPrecapture(mic, sampleRate: 16000);
      await pumpEventQueue();
      mic.emit(1);
      await pumpEventQueue();
      await early.discard();
      expect(early.bufferedBytes, 0);
      expect(mic.cancelled, isTrue);
      expect(mic.disposed, isTrue);
      expect(await early.hasPermission(), isFalse);
      await expectLater(early.start(sampleRate: 16000), throwsStateError);
    });

    test('麦克风还在开的时候就丢掉：开好之后马上关，一块都不留', () async {
      final mic = _Mic()..startGate = Completer<void>();
      final early = AsrPrecapture(mic, sampleRate: 16000);
      await pumpEventQueue();
      final discarding = early.discard();
      mic.startGate!.complete();
      await discarding;
      await pumpEventQueue();
      expect(mic.started, isTrue);
      expect(mic.cancelled, isTrue);
      expect(mic.disposed, isTrue);
      expect(early.bufferedBytes, 0);
    });

    test('存的量有上限：超过就丢最早的', () async {
      final mic = _Mic();
      final early = AsrPrecapture(
        mic,
        sampleRate: 16000,
        maxBuffered: const Duration(milliseconds: 500), // 16000 字节
      );
      await pumpEventQueue();
      for (var i = 0; i < 6; i++) {
        mic.emit(i);
      }
      await pumpEventQueue();
      expect(early.bufferedBytes, lessThanOrEqualTo(16000));
      expect(early.droppedBytes, 6 * 4096 - early.bufferedBytes);
      final got = <int>[];
      (await early.start(sampleRate: 16000)).listen((c) => got.add(c.first));
      await pumpEventQueue();
      expect(got, [3, 4, 5]);
      await early.discard();
    });

    test('采样率对不上、交两次：都拒绝', () async {
      final mic = _Mic();
      final early = AsrPrecapture(mic, sampleRate: 16000);
      await expectLater(early.start(sampleRate: 8000), throwsStateError);
      await early.start(sampleRate: 16000);
      await expectLater(early.start(sampleRate: 16000), throwsStateError);
      await early.discard();
    });

    test('留给重试的那份：识别那边停下（cancel）时还在；用户丢掉（discard）时一起清掉', () async {
      final mic = _Mic();
      final early = AsrPrecapture(mic, sampleRate: 16000, keepForRetry: true);
      await pumpEventQueue();
      mic.emit(1);
      await pumpEventQueue();
      (await early.start(sampleRate: 16000)).listen((_) {});
      mic.emit(2);
      await pumpEventQueue();
      await early.cancel();
      expect(mic.cancelled, isTrue);
      expect(early.keptBytes, 8192);
      final audio = early.takeRecording();
      expect([audio.first, audio[4096]], [1, 2]);
      expect(early.keptBytes, 0);

      final mic2 = _Mic();
      final other = AsrPrecapture(mic2, sampleRate: 16000, keepForRetry: true);
      await pumpEventQueue();
      mic2.emit(3);
      await pumpEventQueue();
      await other.discard();
      expect(other.keptBytes, 0);
      // 不开 keepForRetry 时什么都不留
      final mic3 = _Mic();
      final plain = AsrPrecapture(mic3, sampleRate: 16000);
      await pumpEventQueue();
      mic3.emit(4);
      await pumpEventQueue();
      expect(plain.keptBytes, 0);
      await plain.discard();
    });

    test('AsrProvider 用提前录的那段：不再新开录音', () async {
      var created = 0;
      final asr = AsrProvider(
        audioCaptureFactory: () {
          created++;
          return _Mic();
        },
      );
      final mic = _Mic();
      final early = AsrPrecapture(mic, sampleRate: 16000);
      await pumpEventQueue();
      mic.emit(7);
      await asr.start(null, capture: early); // 只录不识别
      mic.emit(8);
      await pumpEventQueue();
      final wav = await asr.finishAudio();
      expect(created, 0);
      expect(wav.length, 44 + 8192);
      asr.dispose();
    });

    // ---- 0.2.6：松手后立刻停麦克风、连不上时照录到松手、重试按中转的节奏送 ----

    test('0.2.6 endInput：麦克风停掉，已录的照常留着；之后交出去照样放完再结束', () async {
      final mic = _Mic();
      final early = AsrPrecapture(mic, sampleRate: 16000, keepForRetry: true);
      await pumpEventQueue();
      mic.emit(1);
      mic.emit(2);
      await pumpEventQueue();
      await early.endInput();
      expect(mic.stopped, isTrue, reason: '松手后麦克风就停');
      expect(mic.cancelled, isFalse);
      expect(early.inputEnded, isTrue);
      expect(early.bufferedBytes, 8192);
      final got = <int>[];
      final done = Completer<void>();
      (await early.start(
        sampleRate: 16000,
      )).listen((c) => got.add(c.first), onDone: done.complete);
      await done.future.timeout(const Duration(seconds: 1));
      expect(got, [1, 2]);
      await early.dispose();
      expect(mic.disposed, isTrue);
    });

    test('0.2.6 endInput 时已经交出去：后面录到的照常送，流在已录的送完后结束', () async {
      final mic = _Mic();
      final early = AsrPrecapture(mic, sampleRate: 16000);
      await pumpEventQueue();
      mic.emit(1);
      await pumpEventQueue();
      final got = <int>[];
      final done = Completer<void>();
      (await early.start(
        sampleRate: 16000,
      )).listen((c) => got.add(c.first), onDone: done.complete);
      mic.emit(2);
      await pumpEventQueue();
      await early.endInput();
      expect(mic.stopped, isTrue);
      await done.future.timeout(const Duration(seconds: 1));
      expect(got, [1, 2]);
      // 识别那边再来 stop 也不会出错
      await early.stop();
      await early.dispose();
    });

    test('0.2.6 按着的时候连不上（keepAliveOnCancel）：识别那边 cancel / dispose 只是放手，麦克风照录', () async {
      final mic = _Mic();
      final early = AsrPrecapture(mic, sampleRate: 16000, keepForRetry: true);
      await pumpEventQueue();
      early.keepAliveOnCancel = true;
      final got = <int>[];
      final done = Completer<void>();
      (await early.start(
        sampleRate: 16000,
      )).listen((c) => got.add(c.first), onDone: done.complete);
      mic.emit(1);
      await pumpEventQueue();
      await early.cancel();
      await early.dispose();
      await done.future.timeout(const Duration(seconds: 1));
      expect(mic.cancelled, isFalse, reason: '麦克风不关');
      expect(mic.disposed, isFalse);
      expect(got, [1], reason: '放手后不再往识别那边送');
      // 松手前继续说：都留在“重试”的那份里
      mic.emit(2);
      mic.emit(3);
      await pumpEventQueue();
      expect(early.keptBytes, 3 * 4096);
      expect(early.level, greaterThanOrEqualTo(0));
      // 松手：先停麦克风，再丢掉 → 这时才真正关
      early.keepAliveOnCancel = false;
      await early.endInput();
      expect(mic.stopped, isTrue);
      final audio = early.takeRecording();
      expect([audio[0], audio[4096], audio[8192]], [1, 2, 3]);
      await early.discard();
      expect(mic.cancelled, isTrue);
      expect(mic.disposed, isTrue);
    });

    test('0.2.6 默认最多存 8 秒（中转 ready 前最多替我们缓冲 10 秒）', () async {
      final mic = _Mic();
      final early = AsrPrecapture(mic, sampleRate: 16000);
      expect(early.maxBuffered, const Duration(seconds: 8));
      await pumpEventQueue();
      for (var i = 0; i < 70; i++) {
        mic.emit(i);
      }
      await pumpEventQueue();
      expect(early.bufferedBytes, lessThanOrEqualTo(16000 * 2 * 8));
      expect(early.droppedBytes, greaterThan(0));
      await early.discard();
    });
  });

  group('0.2.6 重试：按中转允许的节奏送录音', () {
    test('长录音重试：送的速度不超过“实际经过的时间 + burst”，不会被中转拒（audio_faster_than_realtime）', () async {
      final cloud = _PacedCloud(burst: const Duration(milliseconds: 400));
      final asr = AsrProvider(cloudSessionStarter: (_) async => cloud);
      addTearDown(asr.dispose);
      // 1 秒录音：16000 × 2 × 1 = 32000 字节（每 200 毫秒一块）
      final pcm = Uint8List(32000);
      final watch = Stopwatch()..start();
      final text = await asr.recognizeRecording(
        AipAsrOptions.instance,
        pcm,
        burst: const Duration(milliseconds: 400),
      );
      watch.stop();
      expect(text, '好了。');
      expect(cloud.framesMs.length, 5);
      // 每次送的时候，已经送出去的音频最多比经过的时间多 burst（留 30 毫秒调度误差）
      expect(cloud.worstAheadMs, lessThanOrEqualTo(400 + 30));
      // 不能一口气 4 倍速送完：至少要约 (1000 - 400) 毫秒
      expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(500));
    });

    test('连接很慢（3 秒才连上）：控速从连上之后算，不会被中转拒（audio_faster_than_realtime）', () async {
      final cloud = _PacedCloud(burst: const Duration(milliseconds: 400));
      DateTime? openedAt;
      final asr = AsrProvider(
        cloudSessionStarter: (_) async {
          // 连接 + 验证密钥很慢：中转还没开始计时，手机上也不能提前用掉突发
          await Future<void>.delayed(const Duration(seconds: 3));
          cloud.started = DateTime.now();
          openedAt = cloud.started;
          return cloud;
        },
      );
      addTearDown(asr.dispose);
      final text = await asr.recognizeRecording(
        AipAsrOptions.instance,
        Uint8List(32000), // 1 秒录音
        burst: const Duration(milliseconds: 400),
      );
      final sinceOpen = DateTime.now().difference(openedAt!).inMilliseconds;
      expect(text, '好了。');
      expect(cloud.framesMs.length, 5);
      // 以连上那一刻为起点：已送音频最多比经过的时间多 burst
      expect(cloud.worstAheadMs, lessThanOrEqualTo(400 + 30));
      expect(
        sinceOpen,
        greaterThanOrEqualTo(500),
        reason: '连上之后也要按 1 倍速送够 (1000 - 400) 毫秒',
      );
    });

    test('重试被取消（开始了新的按住）：马上停，不再往下送，返回空', () async {
      late AsrRecordingRetry token;
      final cloud = _PacedCloud(
        burst: const Duration(seconds: 8),
        onFrame: (c, i) {
          if (i == 0) token.cancel();
        },
      );
      final asr = AsrProvider(cloudSessionStarter: (_) async => cloud);
      addTearDown(asr.dispose);
      token = AsrRecordingRetry();
      final text = await asr.recognizeRecording(
        AipAsrOptions.instance,
        Uint8List(32000),
        cancel: token,
        burst: const Duration(seconds: 8),
      );
      expect(text, '');
      expect(cloud.framesMs.length, 1, reason: '第一块之后就不再送了');
      expect(cloud.cancelled, isTrue, reason: '中转那边关掉');
    });

    test('重试开始时就已经取消：连一块都不送，直接关掉', () async {
      final cloud = _PacedCloud();
      final asr = AsrProvider(cloudSessionStarter: (_) async => cloud);
      addTearDown(asr.dispose);
      final token = AsrRecordingRetry()..cancel();
      final text = await asr.recognizeRecording(
        AipAsrOptions.instance,
        Uint8List(32000),
        cancel: token,
      );
      expect(text, '');
      expect(cloud.framesMs, isEmpty);
      expect(cloud.cancelled, isTrue);
    });
  });

  group('本机假语音服务：手指一碰到就开口，从按下算丢了多少', () {
    // 连接 + 验证密钥 + 服务端准备好：用 600 毫秒（PROGRESS-0.2.5 里实测典型值 ≈ 0.3～1.5 秒）
    const readyDelay = Duration(milliseconds: 600);
    // 长按识别出来要 300 毫秒
    const longPress = Duration(milliseconds: 300);
    // 说 2 秒后松手
    const holdFor = Duration(milliseconds: 2000);

    late _LocalAsr server;
    late _World world;

    setUp(() async {
      server = _LocalAsr(readyDelay);
      await server.start();
    });
    tearDown(() async {
      world.close();
      await server.close();
    });

    Future<({int lostMs, int count, bool contiguous})> run({
      required bool early,
    }) async {
      world = _World();
      final asr = AsrProvider(
        audioCaptureFactory: () => _WorldMic(world),
        cloudSessionStarter: (_) => AipAsrSession.open(
          url: server.url,
          credentialProvider: () => 'test',
          appVersion: 'test',
        ),
      );
      final options = AipAsrOptions.instance;
      AsrPrecapture? pre;
      if (early) {
        // 0.2.5：手指按下（t0）就开始录
        pre = AsrPrecapture(
          _WorldMic(world),
          sampleRate: AsrProvider.sampleRateFor(options),
        );
      }
      await Future<void>.delayed(longPress);
      // 确认按住：开始识别（0.2.4 在这里才连服务、连上才开麦克风）
      final starting = asr.start(options, capture: pre);
      final releaseAt = world.t0.add(holdFor);
      await Future<void>.delayed(releaseAt.difference(DateTime.now()));
      // 松手：0.2.5 再录 250 毫秒尾音；还没连上就等连上
      if (early) await Future<void>.delayed(const Duration(milliseconds: 250));
      await starting;
      final text = await asr.finish();
      expect(text, '好。');
      await server.stopped.future.timeout(const Duration(seconds: 3));
      asr.dispose();
      final got = server.received();
      final lostMs = got.first * _chunkMs;
      return (lostMs: lostMs, count: got.count, contiguous: got.contiguous);
    }

    test('0.2.4 的做法：确认按住后才连、连上才开麦克风 —— 前面约 0.9 秒的话丢了', () async {
      final r = await run(early: false);
      // ignore: avoid_print
      print(
        '0.2.4 做法：从按下算丢了 ${r.lostMs} 毫秒；收到 ${r.count} 块，连续=${r.contiguous}',
      );
      expect(r.lostMs, greaterThanOrEqualTo(800));
      expect(r.contiguous, isTrue);
    });

    test('0.2.5：按下就录、存在本机，连上后补发 —— 从按下算丢 0 毫秒，一块不断', () async {
      final r = await run(early: true);
      // ignore: avoid_print
      print(
        '0.2.5 做法：从按下算丢了 ${r.lostMs} 毫秒；收到 ${r.count} 块，连续=${r.contiguous}',
      );
      expect(r.lostMs, 0);
      expect(r.contiguous, isTrue);
      // 2 秒 + 尾音 0.25 秒 ≈ 17 块，至少 15 块
      expect(r.count, greaterThanOrEqualTo(15));
    });

    test('0.2.5：说得很短、松手时还没连上（服务 1.2 秒才 ready）—— 照样一块不少', () async {
      await server.close();
      server = _LocalAsr(const Duration(milliseconds: 1200));
      await server.start();
      world = _World();
      final asr = AsrProvider(
        audioCaptureFactory: () => _WorldMic(world),
        cloudSessionStarter: (_) => AipAsrSession.open(
          url: server.url,
          credentialProvider: () => 'test',
          appVersion: 'test',
        ),
      );
      final options = AipAsrOptions.instance;
      final pre = AsrPrecapture(_WorldMic(world), sampleRate: 16000);
      await Future<void>.delayed(longPress);
      final starting = asr.start(options, capture: pre);
      // 0.8 秒就松手（这时还没连上）
      await Future<void>.delayed(
        world.t0
            .add(const Duration(milliseconds: 800))
            .difference(DateTime.now()),
      );
      expect(asr.isListening, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await starting;
      await asr.finish();
      asr.dispose();
      final got = server.received();
      // ignore: avoid_print
      print('0.2.5 短句：从按下算丢了 ${got.first * _chunkMs} 毫秒；收到 ${got.count} 块');
      expect(got.first, 0);
      expect(got.contiguous, isTrue);
      expect(got.count, greaterThanOrEqualTo(7)); // 0.8 + 0.25 秒 ≈ 8 块
    });
  });
}

/// 一块 = 128 毫秒。
const int _chunkMs = 128;
