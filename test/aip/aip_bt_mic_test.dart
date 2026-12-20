// 语音输入“连着蓝牙耳机时用耳机麦克风”（0.2.0）：lib/aip/aip_bt_mic.dart。
// 系统那一头（有没有耳机、通道切过去没有）和录音组件都换成假的，时间用假时钟。
import 'dart:async';
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_bt_mic.dart';
import 'package:Kelivo/aip/pages/aip_voice_section.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Recorder implements AipRecorder {
  /// 每次开始录时要不要切蓝牙。
  final List<bool> starts = <bool>[];

  /// 带着“切蓝牙”开始时直接报错（系统不让切）。
  bool refuseBluetooth = false;
  int stops = 0, cancels = 0, disposes = 0;
  final List<StreamController<Uint8List>> controllers = [];

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<Stream<Uint8List>> start({
    required int sampleRate,
    required bool bluetooth,
  }) async {
    starts.add(bluetooth);
    if (bluetooth && refuseBluetooth) {
      throw StateError('setCommunicationDevice refused');
    }
    final controller = StreamController<Uint8List>();
    controllers.add(controller);
    return controller.stream;
  }

  @override
  Future<void> stop() async => stops++;

  @override
  Future<void> cancel() async => cancels++;

  @override
  Future<void> dispose() async => disposes++;
}

class _Platform implements AipBtMicPlatform {
  bool headset = false;
  bool route = false;
  bool broken = false;
  int headsetAsked = 0, routedAsked = 0;

  @override
  Future<bool> headsetConnected() async {
    headsetAsked++;
    if (broken) throw StateError('no audio service');
    return headset;
  }

  @override
  Future<bool> routed() async {
    routedAsked++;
    return route;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Recorder recorder;
  late _Platform platform;
  late List<AipBtMicNotice> notices;
  late StreamSubscription<AipBtMicNotice> subscription;
  var switchOn = true;

  setUp(() {
    recorder = _Recorder();
    platform = _Platform();
    notices = [];
    switchOn = true;
    AipAsrAudioCapture.debugResetNotices();
    subscription = AipAsrAudioCapture.notices.listen(notices.add);
  });

  tearDown(() => subscription.cancel());

  AipAsrAudioCapture capture() => AipAsrAudioCapture(
    recorder: recorder,
    platform: platform,
    enabled: () => switchOn,
  );

  /// 在假时钟里开始一次录音。
  AipAsrAudioCapture begin(FakeAsync async) {
    final c = capture();
    Object? error;
    c.start(sampleRate: 16000).catchError((Object e) {
      error = e;
      return const Stream<Uint8List>.empty();
    });
    async.flushMicrotasks();
    expect(error, isNull);
    return c;
  }

  group('用哪个麦克风', () {
    test('连着蓝牙耳机、开关开着：让录音切到耳机；切过去了就不提示；说完释放录音组件（通道随之恢复）', () {
      fakeAsync((async) {
        platform
          ..headset = true
          ..route = true;
        final c = begin(async);
        expect(recorder.starts, [true]);
        expect(c.usedBluetooth, isTrue);
        async.elapse(const Duration(seconds: 30));
        expect(notices, isEmpty);
        expect(c.usedBluetooth, isTrue);

        c.stop();
        c.dispose();
        async.flushMicrotasks();
        expect(recorder.stops, 1);
        expect(recorder.disposes, 1, reason: '释放录音组件时它把蓝牙通道恢复原样');
        // 说完之后不再去问系统
        final asked = platform.routedAsked;
        async.elapse(const Duration(seconds: 10));
        expect(platform.routedAsked, asked);
      });
    });

    test('没连蓝牙耳机：用手机麦克风，不碰蓝牙，也不提示', () {
      fakeAsync((async) {
        platform.headset = false;
        final c = begin(async);
        expect(recorder.starts, [false]);
        expect(c.usedBluetooth, isFalse);
        async.elapse(const Duration(seconds: 10));
        expect(platform.routedAsked, 0);
        expect(notices, isEmpty);
      });
    });

    test('开关关着：连着耳机也用手机麦克风，连“有没有耳机”都不去问', () {
      fakeAsync((async) {
        switchOn = false;
        platform
          ..headset = true
          ..route = true;
        final c = begin(async);
        expect(recorder.starts, [false]);
        expect(c.usedBluetooth, isFalse);
        expect(platform.headsetAsked, 0);
        async.elapse(const Duration(seconds: 10));
        expect(platform.routedAsked, 0);
        expect(notices, isEmpty);
      });
    });

    test('问不到有没有耳机（系统接口出错）：当作没有，照常用手机麦克风', () {
      fakeAsync((async) {
        platform.broken = true;
        begin(async);
        expect(recorder.starts, [false]);
        expect(notices, isEmpty);
      });
    });
  });

  group('切不过去就退回手机麦克风', () {
    test('系统不让切（开始时就报错）：改用手机麦克风重新开始，提示一次；之后再遇到不重复提示', () {
      fakeAsync((async) {
        platform.headset = true;
        recorder.refuseBluetooth = true;
        final first = begin(async);
        // 先带着“切蓝牙”试了一次，被拒后收拾干净，再用手机麦克风开始
        expect(recorder.starts, [true, false]);
        expect(recorder.cancels, 1);
        expect(first.usedBluetooth, isFalse);
        expect(notices, [AipBtMicNotice.refused]);
        expect(notices.single.message, contains('手机自己的麦克风'));
        async.elapse(const Duration(seconds: 10));
        expect(platform.routedAsked, 0, reason: '已经退回手机麦克风，不用再盯蓝牙');

        // 下一次说话：照样退回，但不再弹同一句
        first.dispose();
        begin(async);
        expect(recorder.starts, [true, false, true, false]);
        expect(notices, [AipBtMicNotice.refused]);
      });
    });

    test('约 2 秒还没切过去（超时）：录音一直在用手机麦克风录，不用重来；提示一次', () {
      fakeAsync((async) {
        platform
          ..headset = true
          ..route = false;
        final c = begin(async);
        expect(recorder.starts, [true]);
        async.elapse(const Duration(milliseconds: 1500));
        expect(notices, isEmpty, reason: '还在等');
        async.elapse(const Duration(milliseconds: 800));
        expect(notices, [AipBtMicNotice.timeout]);
        expect(c.usedBluetooth, isFalse);
        // 录音没有被停掉、也没有重新开始
        expect(recorder.starts, [true]);
        expect(recorder.stops + recorder.cancels, 0);
        expect(recorder.controllers.single.isClosed, isFalse);
        // 不再盯了
        final asked = platform.routedAsked;
        async.elapse(const Duration(seconds: 10));
        expect(platform.routedAsked, asked);

        // 下一次还是切不过去：不重复提示
        c.dispose();
        begin(async);
        async.elapse(const Duration(seconds: 3));
        expect(notices, [AipBtMicNotice.timeout]);
      });
    });

    test('切得慢一点（1 秒多才接通）：算切过去了，不提示', () {
      fakeAsync((async) {
        platform
          ..headset = true
          ..route = false;
        final c = begin(async);
        async.elapse(const Duration(milliseconds: 1200));
        platform.route = true;
        async.elapse(const Duration(seconds: 5));
        expect(notices, isEmpty);
        expect(c.usedBluetooth, isTrue);
      });
    });
  });

  group('录音途中耳机断开', () {
    test('系统把录音换回手机麦克风，录音不中断；发现后提示（每次都提示）', () {
      fakeAsync((async) {
        platform
          ..headset = true
          ..route = true;
        final c = begin(async);
        async.elapse(const Duration(seconds: 5));
        expect(notices, isEmpty);
        // 耳机关机 / 走远了
        platform
          ..headset = false
          ..route = false;
        async.elapse(const Duration(milliseconds: 1100));
        expect(notices, [AipBtMicNotice.lost]);
        expect(notices.single.message, contains('没有中断'));
        expect(c.usedBluetooth, isFalse);
        // 我们没有去停录音，录音那条流还开着
        expect(recorder.starts, [true]);
        expect(recorder.stops + recorder.cancels, 0);
        expect(recorder.controllers.single.isClosed, isFalse);

        // 换一次再断：这句每次都提示
        c.dispose();
        platform
          ..headset = true
          ..route = true;
        begin(async);
        async.elapse(const Duration(seconds: 2));
        platform.route = false;
        async.elapse(const Duration(milliseconds: 1100));
        expect(notices, [AipBtMicNotice.lost, AipBtMicNotice.lost]);
      });
    });

    test('已经说完了之后耳机才断：不提示', () {
      fakeAsync((async) {
        platform
          ..headset = true
          ..route = true;
        final c = begin(async);
        async.elapse(const Duration(seconds: 2));
        c.cancel();
        async.flushMicrotasks();
        platform.route = false;
        async.elapse(const Duration(seconds: 5));
        expect(notices, isEmpty);
      });
    });
  });

  group('录音设置与开关', () {
    test('交给录音组件的设置：16k / 16 位 / 单声道不变，只多一项“要不要切蓝牙”', () {
      for (final bluetooth in [true, false]) {
        final config = RecordAipRecorder.configFor(
          sampleRate: 16000,
          bluetooth: bluetooth,
        );
        expect(config.encoder, AudioEncoder.pcm16bits);
        expect(config.sampleRate, 16000);
        expect(config.numChannels, 1);
        expect(config.autoGain, isFalse);
        expect(config.echoCancel, isFalse);
        expect(config.noiseSuppress, isFalse);
        expect(config.androidConfig.manageBluetooth, bluetooth);
        expect(
          (config.toMap()['androidConfig'] as Map)['manageBluetooth'],
          bluetooth,
        );
      }
    });

    test('开关默认开；关掉会记住', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = AipVoiceSettings.instance..debugReset();
      addTearDown(settings.debugReset);
      await settings.load();
      expect(settings.bluetoothMic, isTrue);
      var changed = 0;
      void listener() => changed++;
      settings.addListener(listener);
      addTearDown(() => settings.removeListener(listener));
      await settings.setBluetoothMic(false);
      expect(settings.bluetoothMic, isFalse);
      expect(changed, 1);
      // 重新启动：读回来还是关
      settings.debugReset();
      expect(settings.bluetoothMic, isTrue);
      await settings.load();
      expect(settings.bluetoothMic, isFalse);
      await settings.setBluetoothMic(true);
    });

    testWidgets('设置页里的开关：默认开着，点一下关掉', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final settings = AipVoiceSettings.instance..debugReset();
      addTearDown(settings.debugReset);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: AipVoiceSection())),
      );
      expect(find.text('连着蓝牙耳机时用耳机麦克风'), findsOneWidget);
      // 0.2.9：副标题说明这个开关只管“点麦克风说话”，按住说话固定用手机麦克风
      expect(find.textContaining('点麦克风说话时生效'), findsOneWidget);
      final tile = find.byType(SwitchListTile);
      expect(tester.widget<SwitchListTile>(tile).subtitle, isNotNull);
      expect(tester.widget<SwitchListTile>(tile).value, isTrue);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(settings.bluetoothMic, isFalse);
      expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    });
  });
}
