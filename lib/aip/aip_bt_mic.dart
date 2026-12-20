// AI Pilot：语音输入“连着蓝牙耳机时用耳机麦克风”。
//
// 做法：
//   - 设置里的开关开着（默认开）、而且系统里连着带麦克风的蓝牙耳机（经典蓝牙的通话通道，或 LE Audio 耳机）时，
//     让录音组件把录音切到蓝牙通话通道：Android 12 及以上用 AudioManager.setCommunicationDevice，
//     更早的系统用 startBluetoothSco（等不到接通最多 2.5 秒就不等了）。这一步是 record 组件自带的
//     （AndroidRecordConfig.manageBluetooth），录音组件释放时它把通道恢复原样——我们每次说完都会释放。
//   - 没连耳机、开关关着：根本不碰蓝牙，用手机自己的麦克风。
//   - 系统不让切 / 切的时候出错：退回手机麦克风重新开始录，提示一次。
//   - 开始之后约 2 秒还没切过去：照常用手机麦克风录（录音没有停过），提示一次。
//   - 录音途中耳机断开：系统自己把录音换回手机麦克风，录音不中断；这里只负责发现并提示。
//
// 权限：只用到 MODIFY_AUDIO_SETTINGS（安装时自动给，不弹对话框）。检测耳机和切通道都只经
// AudioManager，不经蓝牙接口，所以不需要“附近的设备”（BLUETOOTH_CONNECT）权限。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/services/asr/asr_audio_capture.dart';

/// 设置里的那个开关（存在这台手机上，不跟账号走）。
class AipVoiceSettings extends ChangeNotifier {
  AipVoiceSettings._();
  static final AipVoiceSettings instance = AipVoiceSettings._();

  static const String _key = 'aip_voice_bt_mic';

  bool _bluetoothMic = true;
  bool _loaded = false;

  /// 连着蓝牙耳机时用耳机麦克风。默认开。
  bool get bluetoothMic => _bluetoothMic;

  /// 启动时读一次；读不到就用默认值。
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(_key);
      if (saved != null && saved != _bluetoothMic) {
        _bluetoothMic = saved;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> setBluetoothMic(bool value) async {
    if (_bluetoothMic == value) return;
    _bluetoothMic = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_key, value);
    } catch (_) {}
  }

  /// 仅测试用：回到默认、下次重新读。
  @visibleForTesting
  void debugReset() {
    _bluetoothMic = true;
    _loaded = false;
  }
}

/// 给用户的提示。
enum AipBtMicNotice {
  /// 系统不让切到耳机麦克风（或切的时候出错），退回了手机麦克风。
  refused('系统没让这个 App 用蓝牙耳机的麦克风，这次用的是手机自己的麦克风。'),

  /// 约 2 秒还没切过去，用的是手机麦克风。
  timeout('没能切到蓝牙耳机的麦克风，这次用的是手机自己的麦克风。'),

  /// 录音途中耳机断开，换回了手机麦克风。
  lost('蓝牙耳机断开了，已经换回手机自己的麦克风，语音输入没有中断。');

  const AipBtMicNotice(this.message);
  final String message;
}

/// 系统那一头：只看，不改任何设置。
abstract class AipBtMicPlatform {
  /// 现在有没有带麦克风的蓝牙耳机连着。
  Future<bool> headsetConnected();

  /// 现在录音走的是不是蓝牙耳机的通话通道。
  Future<bool> routed();
}

class ChannelAipBtMicPlatform implements AipBtMicPlatform {
  const ChannelAipBtMicPlatform();
  static const MethodChannel _channel = MethodChannel('aip/device');

  Future<bool> _flag(String name) async {
    try {
      final map = await _channel.invokeMethod<Map<Object?, Object?>>('btMic');
      return map?[name] == true;
    } catch (_) {
      // 问不到（非安卓、旧的原生端）：当作没有耳机
      return false;
    }
  }

  @override
  Future<bool> headsetConnected() => _flag('headset');

  @override
  Future<bool> routed() => _flag('routed');
}

/// 录音组件那一头（测试里换成假的）。
abstract class AipRecorder {
  Future<bool> hasPermission();

  /// 开始录：16 位、单声道 PCM，[sampleRate] 赫兹。[bluetooth]：让组件把录音切到蓝牙耳机的通话通道。
  Future<Stream<Uint8List>> start({
    required int sampleRate,
    required bool bluetooth,
  });
  Future<void> stop();
  Future<void> cancel();
  Future<void> dispose();
}

class RecordAipRecorder implements AipRecorder {
  RecordAipRecorder([AudioRecorder? recorder])
    : _recorder = recorder ?? AudioRecorder();
  final AudioRecorder _recorder;

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  /// 录音的设置。[bluetooth]：让组件在连着蓝牙耳机时把录音切到耳机的通话通道（录音组件释放时恢复）。
  static RecordConfig configFor({
    required int sampleRate,
    required bool bluetooth,
  }) => RecordConfig(
    encoder: AudioEncoder.pcm16bits,
    sampleRate: sampleRate,
    numChannels: 1,
    // 和上游的录音设置一样：不做自动增益、回声消除、降噪，保持原始信号
    autoGain: false,
    echoCancel: false,
    noiseSuppress: false,
    streamBufferSize: 4096,
    androidConfig: AndroidRecordConfig(manageBluetooth: bluetooth),
  );

  @override
  Future<Stream<Uint8List>> start({
    required int sampleRate,
    required bool bluetooth,
  }) => _recorder.startStream(
    configFor(sampleRate: sampleRate, bluetooth: bluetooth),
  );

  @override
  Future<void> stop() => _recorder.stop();

  @override
  Future<void> cancel() => _recorder.cancel();

  @override
  Future<void> dispose() => _recorder.dispose();
}

/// 语音输入用的录音（代替上游的 RecordAsrAudioCapture），多了“连着蓝牙耳机时用耳机麦克风”。
class AipAsrAudioCapture implements AsrAudioCapture {
  AipAsrAudioCapture({
    AipRecorder? recorder,
    this.platform = const ChannelAipBtMicPlatform(),
    bool Function()? enabled,
    this.settle = const Duration(seconds: 2),
    this.poll = const Duration(seconds: 1),
  }) : _recorder = recorder ?? RecordAipRecorder(),
       _enabled = enabled ?? (() => AipVoiceSettings.instance.bluetoothMic);

  /// 给界面的提示（哪个输入栏正在录音，哪个就显示）。
  static Stream<AipBtMicNotice> get notices => _notices.stream;
  static final StreamController<AipBtMicNotice> _notices =
      StreamController<AipBtMicNotice>.broadcast();

  // “退回手机麦克风”的两种提示，每次运行各只提示一次，免得每次说话都弹
  static final Set<AipBtMicNotice> _shown = <AipBtMicNotice>{};

  /// 仅测试用：把“提示过了”的记录清掉。
  @visibleForTesting
  static void debugResetNotices() => _shown.clear();

  /// 仅测试用：直接发一条提示（试界面怎么显示）。
  @visibleForTesting
  static void debugEmit(AipBtMicNotice notice) => _notices.add(notice);

  static void _notify(AipBtMicNotice notice) {
    if (notice != AipBtMicNotice.lost && !_shown.add(notice)) return;
    _notices.add(notice);
  }

  final AipRecorder _recorder;
  final AipBtMicPlatform platform;
  final bool Function() _enabled;

  /// 开始之后最多等多久看有没有切到耳机上。
  final Duration settle;

  /// 切过去之后多久看一次耳机还在不在。
  final Duration poll;

  bool _started = false;
  bool _disposed = false;
  Timer? _watch;

  /// 这一次录音是不是让组件去切蓝牙通道了（给测试和自检看）。
  bool usedBluetooth = false;

  /// AI Pilot（0.2.5）：只用手机麦克风（按住说话时手机就在手里、离嘴近；切蓝牙通道要等
  /// 0.5～2.5 秒，录音组件等通道切好才开始录，这段话会丢）。
  bool phoneMicOnly = false;

  @override
  Future<bool> hasPermission() {
    _ensureNotDisposed();
    return _recorder.hasPermission();
  }

  @override
  Future<Stream<Uint8List>> start({required int sampleRate}) async {
    _ensureNotDisposed();
    if (_started) throw StateError('PCM audio capture is already active.');
    if (sampleRate <= 0) {
      throw ArgumentError.value(sampleRate, 'sampleRate', 'Must be positive');
    }
    var bluetooth = false;
    if (_enabled() && !phoneMicOnly) {
      try {
        bluetooth = await platform.headsetConnected();
      } catch (_) {
        bluetooth = false;
      }
    }
    Stream<Uint8List> stream;
    if (bluetooth) {
      try {
        stream = await _recorder.start(sampleRate: sampleRate, bluetooth: true);
      } catch (_) {
        // 系统不让切、或切的时候出错：退回手机麦克风重新开始
        bluetooth = false;
        try {
          await _recorder.cancel();
        } catch (_) {}
        stream = await _recorder.start(
          sampleRate: sampleRate,
          bluetooth: false,
        );
        _notify(AipBtMicNotice.refused);
      }
    } else {
      stream = await _recorder.start(sampleRate: sampleRate, bluetooth: false);
    }
    _started = true;
    usedBluetooth = bluetooth;
    if (bluetooth) _watchRoute();
    return stream;
  }

  /// 看有没有真的切到耳机上；切过去之后盯着耳机还在不在。
  void _watchRoute() {
    // 按查了几次来算等了多久（每 250 毫秒查一次）
    var waited = Duration.zero;
    var routed = false;
    var busy = false;
    const step = Duration(milliseconds: 250);
    Future<void> tick(Timer timer) async {
      if (busy) return;
      busy = true;
      if (!routed) waited += step;
      bool now;
      try {
        now = await platform.routed();
      } catch (_) {
        now = false;
      }
      busy = false;
      if (!_started || _disposed || !identical(_watch, timer)) return;
      if (!routed) {
        if (now) {
          // 切过去了：之后慢一点看
          routed = true;
          timer.cancel();
          _watch = Timer.periodic(poll, tick);
        } else if (waited >= settle) {
          // 等不到：录音一直在用手机麦克风录，不用重来
          timer.cancel();
          _watch = null;
          usedBluetooth = false;
          _notify(AipBtMicNotice.timeout);
        }
        return;
      }
      if (!now) {
        // 耳机断开了：系统已经把录音换回手机麦克风
        timer.cancel();
        _watch = null;
        usedBluetooth = false;
        _notify(AipBtMicNotice.lost);
      }
    }

    _watch = Timer.periodic(step, tick);
  }

  void _stopWatching() {
    _watch?.cancel();
    _watch = null;
  }

  @override
  Future<void> stop() async {
    _stopWatching();
    if (_disposed || !_started) return;
    _started = false;
    await _recorder.stop();
  }

  @override
  Future<void> cancel() async {
    _stopWatching();
    if (_disposed || !_started) return;
    _started = false;
    await _recorder.cancel();
  }

  /// 释放录音组件：切过蓝牙通道的话，组件在这里把通道恢复原样。
  @override
  Future<void> dispose() async {
    _stopWatching();
    if (_disposed) return;
    _disposed = true;
    _started = false;
    await _recorder.dispose();
  }

  void _ensureNotDisposed() {
    if (_disposed) throw StateError('PCM audio capture has been disposed.');
  }
}
