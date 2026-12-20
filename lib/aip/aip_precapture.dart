// AI Pilot（0.2.5 起）：按住说话——手指一按下就开始录，先存在本机。
//
// 0.2.4 是确认“按住了”（长按 0.3 秒）之后才去连语音服务，连上、等到 ready 才开麦克风，
// 按下后 1～2 秒里说的话全丢了（见 PROGRESS-0.2.5 的分段表）。现在：
// - 手指按下：麦克风马上开始录，录到的音频存在内存里（不上传、不落盘）；
// - 只是点了一下（没到按住）、或者滑走：整段丢掉，麦克风关掉，一个字节都不出手机；
// - 确认按住：把它交给 [AsrProvider.start]（作为这次的录音）。连接、握手的这段时间它照常在录；
//   等 AsrProvider 来取时，从按下那一刻起存着的音频原样排在最前面，后面接实时的。
// - 松手：按住说话那边在松手 + 250 毫秒时调 [endInput] 停掉麦克风（之后只等连接、送完已录的）。
// - 按着的时候识别那边出错了（比如飞行模式连不上）：[keepAliveOnCancel] 开着时，识别那边的
//   cancel / dispose 只是“放手”，麦克风照录到松手，好让“重试”拿到完整的话。
//
// 存的量有上限（[maxBuffered]，默认 8 秒：中转在 ready 之前最多替我们缓冲 10 秒，留点余量）；
// 超过就丢最早的（正常按住说话一两秒内就交出去了，到不了上限）。
import 'dart:async';
import 'dart:typed_data';

import '../core/services/asr/asr_audio_capture.dart';

class AsrPrecapture implements AsrAudioCapture {
  /// 创建即开始录（手指按下时调）。[inner] 是真正的录音组件。
  AsrPrecapture(
    this._inner, {
    required this.sampleRate,
    this.maxBuffered = const Duration(seconds: 8),
    this.keepForRetry = false,
    this.maxKept = const Duration(seconds: 60),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    pressedAt = _now();
    _starting = _begin();
  }

  final AsrAudioCapture _inner;
  final int sampleRate;
  final Duration maxBuffered;

  /// 另外留一份从按下起的全部音频（只在内存里），识别没成功时可以“重试”再识别一次。
  /// 用户自己丢掉（点一下、上滑取消）时这份也一起清掉；识别那边停下（[cancel] / [dispose]）时留着，
  /// 由按住说话那边决定给不给重试、什么时候清（[takeRecording] / [forget] / [discard]）。最多留 [maxKept]。
  final bool keepForRetry;
  final Duration maxKept;
  final BytesBuilder _kept = BytesBuilder(copy: false);
  final DateTime Function() _now;

  /// 开着时，识别那边的 [cancel] / [dispose] 只是不再往它那里送，麦克风照录
  /// （按住说话在手指按着时打开，松手时关掉）。麦克风之后由 [endInput] / [discard] 关。
  bool keepAliveOnCancel = false;

  /// 手指按下（开始录）的时间；第一块音频到的时间。
  late final DateTime pressedAt;
  DateTime? firstChunkAt;

  late final Future<void> _starting;
  Object? _startError;
  StackTrace? _startStack;

  final List<Uint8List> _buffer = <Uint8List>[];
  int _bufferedBytes = 0;
  int _droppedBytes = 0;
  StreamSubscription<Uint8List>? _subscription;
  StreamController<Uint8List>? _out;
  bool _closed = false;
  bool _detached = false;
  bool _inputEnded = false;
  bool _innerStarted = false;
  bool _innerShut = false;
  bool _innerDone = false;
  final Completer<void> _innerDoneSignal = Completer<void>();

  /// 最近一块音频的音量（0～1）：连上之前面板的波形用它。
  double level = 0;

  /// 交出去之前存了多少字节（测试、统计用）。
  int get bufferedBytes => _bufferedBytes;

  /// 因为超过上限丢掉的最早的字节数（正常是 0）。
  int get droppedBytes => _droppedBytes;

  /// 已经交给 [AsrProvider] 了没有。
  bool get handedOff => _out != null;

  /// 已经关掉（丢掉）了没有。
  bool get discarded => _closed;

  /// 麦克风没开起来（被占用、出错）。
  bool get failed => _startError != null;

  /// 麦克风已经停了（[endInput]）。
  bool get inputEnded => _inputEnded;

  /// 等麦克风开好：开起来了（而且还没被丢掉）返回 true。
  Future<bool> get ready async {
    await _starting;
    return _startError == null && !_closed;
  }

  int get _maxBytes => sampleRate * 2 * maxBuffered.inMilliseconds ~/ 1000;
  int get _maxKeptBytes => sampleRate * 2 * maxKept.inMilliseconds ~/ 1000;

  /// 留着的那份有多少字节。
  int get keptBytes => _kept.length;

  /// 拿走留着的那份（拿走后这里就不再有了）。
  Uint8List takeRecording() => _kept.takeBytes();

  /// 留着的那份不要了。
  void forget() => _kept.clear();

  Future<void> _begin() async {
    try {
      final stream = await _inner.start(sampleRate: sampleRate);
      _innerStarted = true;
      if (_closed || _inputEnded) {
        // 还在开的时候就已经被丢掉 / 停掉了（点一下就松手）：接上流（不接的话有的录音组件关流会一直等），
        // 关掉录音，再断开
        final drain = stream.listen((_) {}, onError: (Object _) {});
        if (_closed) {
          await _shutInner();
        } else {
          try {
            await _inner.stop();
          } catch (_) {}
          _markDone();
        }
        unawaited(drain.cancel().catchError((Object _) {}));
        return;
      }
      _subscription = stream.listen(
        _onChunk,
        onError: (Object error, StackTrace stack) {
          final out = _out;
          if (out != null && !out.isClosed && !_detached) {
            out.addError(error, stack);
          }
        },
        onDone: _markDone,
        cancelOnError: false,
      );
    } catch (error, stack) {
      _startError = error;
      _startStack = stack;
    }
  }

  void _onChunk(Uint8List chunk) {
    if (_closed) return;
    firstChunkAt ??= _now();
    level = normalizedPcm16Level(chunk);
    if (keepForRetry) {
      if (_kept.length + chunk.length <= _maxKeptBytes) {
        _kept.add(chunk);
      } else if (_detached) {
        // 识别那边已经放手、留着的也满了：没必要再录
        unawaited(endInput());
      }
    }
    final out = _out;
    if (out != null) {
      if (!out.isClosed && !_detached) out.add(chunk);
      return;
    }
    _buffer.add(chunk);
    _bufferedBytes += chunk.length;
    while (_bufferedBytes > _maxBytes && _buffer.length > 1) {
      final dropped = _buffer.removeAt(0).length;
      _bufferedBytes -= dropped;
      _droppedBytes += dropped;
    }
  }

  void _markDone() {
    _innerDone = true;
    if (!_innerDoneSignal.isCompleted) _innerDoneSignal.complete();
    final out = _out;
    if (out != null && !out.isClosed) unawaited(out.close());
  }

  /// 停掉麦克风（松手 + 尾音之后）。已经录到的照常留着：没交出去的交出去时照样放完，
  /// 交出去的流放完已录的就结束。
  Future<void> endInput() async {
    if (_closed || _inputEnded) return;
    _inputEnded = true;
    await _starting;
    if (!_innerStarted || _closed || _innerDone) return;
    try {
      await _inner.stop();
    } catch (_) {}
    // 录音组件停了之后它的流会把最后几块送完再结束：等它（最多 1 秒）
    if (!_innerDone) {
      await _innerDoneSignal.future.timeout(
        const Duration(seconds: 1),
        onTimeout: () {},
      );
    }
    if (!_innerDone) {
      // 兜底：流一直没结束
      _cancelSubscription();
      _markDone();
    }
  }

  /// 只是点了一下、或者用户取消：存着的全丢掉（包括留着重试的那份），麦克风关掉。
  Future<void> discard() {
    _kept.clear();
    return _shut();
  }

  /// 关掉麦克风、释放录音组件、丢掉还没交出去的那些；留着重试的那份不动。
  Future<void> _shut() async {
    if (_closed) return;
    _closed = true;
    _buffer.clear();
    _bufferedBytes = 0;
    // 取消订阅只是收尾：有的录音组件在流结束之后再 cancel，返回的 Future 要过一阵才完成，
    // 不能让它挡住关麦克风（不然“丢掉”之后麦克风还开着）
    _cancelSubscription();
    final out = _out;
    if (out != null && !out.isClosed) unawaited(out.close());
    // 录音组件还在开：[_begin] 开完看到已经丢掉了会自己关；开失败了也要释放
    await _starting;
    await _shutInner();
  }

  void _cancelSubscription() {
    final sub = _subscription;
    _subscription = null;
    if (sub == null) return;
    unawaited(sub.cancel().catchError((Object _) {}));
  }

  Future<void> _shutInner() async {
    if (_innerShut) return;
    _innerShut = true;
    try {
      await _inner.cancel();
    } catch (_) {}
    try {
      await _inner.dispose();
    } catch (_) {}
  }

  /// 识别那边放手（[keepAliveOnCancel] 开着时）：不再往它那里送，麦克风照录。
  void _detach() {
    _detached = true;
    final out = _out;
    if (out != null && !out.isClosed) unawaited(out.close());
  }

  // ---- 交给 AsrProvider 之后，它当作普通的录音来用 ----

  /// 只有已经授权时才会提前录，这里不再问。
  @override
  Future<bool> hasPermission() async => !_closed && _startError == null;

  /// 交出去：先把从按下起存着的音频按顺序放出来，后面接实时的。
  @override
  Future<Stream<Uint8List>> start({required int sampleRate}) async {
    if (_closed || _detached) {
      throw StateError('The early recording was discarded.');
    }
    if (_out != null) {
      throw StateError('The early recording is already in use.');
    }
    if (sampleRate != this.sampleRate) {
      throw StateError('Sample rate changed after the recording started.');
    }
    await _starting;
    final error = _startError;
    if (error != null) Error.throwWithStackTrace(error, _startStack!);
    if (_closed || _detached) {
      throw StateError('The early recording was discarded.');
    }
    final out = StreamController<Uint8List>();
    _out = out;
    for (final chunk in _buffer) {
      out.add(chunk);
    }
    _buffer.clear();
    _bufferedBytes = 0;
    if (_innerDone) unawaited(out.close());
    return out.stream;
  }

  /// 识别那边说完了：停麦克风，交出去的流放完已录的就结束。
  @override
  Future<void> stop() async {
    if (_closed) return;
    if (_inputEnded) {
      // 已经停过（松手时）：只等流结束
      if (!_innerDone) {
        await _innerDoneSignal.future.timeout(
          const Duration(seconds: 1),
          onTimeout: () {},
        );
      }
      if (!_innerDone) _markDone();
      return;
    }
    await endInput();
  }

  /// 识别那边不要了（取消、出错）：关麦克风；按着的时候（[keepAliveOnCancel]）只放手、照录。
  /// 留着重试的那份不动（用户自己取消时按住说话那边会调 [discard]）。
  @override
  Future<void> cancel() async {
    if (keepAliveOnCancel && !_closed) {
      _detach();
      return;
    }
    await _shut();
  }

  /// 识别那边用完了：释放录音组件；按着的时候（[keepAliveOnCancel]）只放手。
  @override
  Future<void> dispose() async {
    if (keepAliveOnCancel && !_closed) {
      _detach();
      return;
    }
    await _shut();
  }
}
