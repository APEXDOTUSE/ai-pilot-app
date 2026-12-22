// AI Pilot 语音输入：和我们自己的语音中转说话的那一层（协议 v1，见 aip-asr/docs/protocol.md）。
//
// 一次语音输入 = 一条 WebSocket 连接：
//   连上（请求头带凭证）→ 发 start → 立刻开始发音频（200 毫秒一帧）→ 边说边收 partial / final
//   → 说完发 stop，等 final 和 done → 连接关闭。取消发 cancel。
// 这里只管协议和文字的拼接；麦克风、界面、状态都是上游原有的（AsrProvider / 输入栏），
// 这个类实现上游的 CloudAsrSession 接口接进去。
//
// 地址只在 aip_config.dart；凭证用 App 现有的（账号登录 = 登录令牌，密钥登录 = Claude 那把密钥）；
// 连接走 dart:io 的 WebSocket，底下是 HttpClient，所以同样受网络白名单（aip_network_guard.dart）管。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../core/services/asr/asr_service_options.dart';
import '../core/services/asr/cloud_asr_service.dart';
import 'aip_config.dart';
import 'aip_device.dart';
import 'aip_selftest.dart' show kAipSelfTest;
import 'aip_session.dart';

/// 输入栏用的“语音识别服务”这一项：固定就是我们自己的语音中转，没有可配置的东西。
class AipAsrOptions extends AsrServiceOptions {
  // 上游的“种类”枚举里没有我们这一种，加一个值要改它八处穷举的 switch（都在已收起的语音设置页里）。
  // 这里借用一个现成的值，只为满足基类；代码里按类型（is AipAsrOptions）认我们的服务，
  // 没有任何地方按这个值判断。
  AipAsrOptions._()
    : super(id: 'aip-asr', name: 'AI Pilot', kind: AsrServiceKind.dashScope);
  static final AipAsrOptions instance = AipAsrOptions._();

  @override
  bool get isConfigured => true;

  @override
  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'kind': 'aip'};
}

/// 语音输入出错。[message] 是可以直接给用户看的中文；[code] 是协议里的错误码，
/// 本地产生的错误（连不上、断线、超时）用 `network` / `disconnected` / `timeout`。
class AipAsrException extends AsrException {
  const AipAsrException(this.code, super.message, {this.retryAfterSeconds});
  final String code;
  final int? retryAfterSeconds;

  bool get accessUnavailable => code == 'service_off' || code == 'not_enabled';

  @override
  String toString() => 'AipAsrException: $message';
}

/// 服务端自动结束（不是出错）：已经识别的文字照样有效，[message] 提示给用户。
class AipAsrNotice {
  const AipAsrNotice(this.reason, this.message);
  final String reason;
  final String message;
}

/// 文案：每个错误码、每种自动结束的原因各一句中文。只在这里改。
abstract final class AipAsrText {
  static String _wait(int? seconds) {
    if (seconds == null || seconds <= 0) return '请稍后再试';
    if (seconds < 90) return '请 $seconds 秒后再试';
    if (seconds < 5400) return '请 ${(seconds / 60).round()} 分钟后再试';
    return '请 ${(seconds / 3600).round()} 小时后再试';
  }

  /// 协议第 6 节的错误码 → 给用户看的话。认不出的码用服务端给的 [serverMessage]。
  static String error(String code, {String? serverMessage, int? retryAfter}) {
    switch (code) {
      case 'no_key':
        return '语音输入要用这台手机的 API 密钥，现在一把可用的都没有，所以暂时用不了。'
            '可以到“设置”里刷新模型列表试试；仍然不行请退出后重新登录。';
      case 'unauthorized':
        return 'API 密钥无效或已停用，语音输入用不了。请到“设置”里刷新模型列表；仍然不行请退出后重新登录。';
      case 'account_disabled':
        return '账号或 API 密钥已被停用，语音输入用不了。';
      case 'insufficient_balance':
        return '余额或套餐额度不足，充值或续费后才能使用语音输入。';
      case 'access_denied':
        return '这把 API 密钥设了 IP 限制，当前网络不在允许范围内。请换个网络，或到平台上修改这把密钥的 IP 限制。';
      case 'auth_unavailable':
        return '暂时无法确认登录状态，请稍后再试。';
      case 'service_off':
      case 'feature_off':
        return '语音输入暂时关闭了，请先用键盘输入。';
      case 'not_enabled':
        return '语音输入还没有对这个账号开放。';
      case 'busy':
        return '现在用语音输入的人太多，请稍后再试。';
      case 'already_active':
        return '上一次语音输入还没结束，请稍等几秒再试。';
      case 'rate_limited':
        return '语音输入用得太频繁了，${_wait(retryAfter)}。';
      case 'daily_quota':
        return '今天的语音输入时长已经用完，明天再来。';
      case 'budget_exhausted':
        return '今天平台的语音输入总量已经用完，明天再来。';
      case 'bad_request':
      case 'unsupported_format':
        return '这个版本的语音输入和服务器对不上，请升级 App 后再试。';
      case 'start_timeout':
        return '语音输入没能及时开始，请再试一次。';
      case 'upstream':
        return '语音识别服务出了点问题，请再试一次。';
      case 'server_shutdown':
        return '语音服务正在重启，请稍后再试。';
      case 'internal':
        return '语音服务出错了，请再试一次。';
      case 'unavailable':
        return '语音服务暂时不可用，请稍后再试。';
      case 'network':
        return '连不上语音服务，请检查网络后再试。';
      case 'disconnected':
        return '语音输入的连接断开了，请再试一次。';
      case 'timeout':
        return '语音服务没有响应，请再试一次。';
    }
    final text = (serverMessage ?? '').trim();
    return text.isNotEmpty ? text : '语音输入出错了，请再试一次。';
  }

  /// 服务端自动结束的原因 → 给用户看的话。返回空表示不用提示（正常的 stop / cancel）。
  static String done(String reason, {String? serverMessage}) {
    switch (reason) {
      case 'stop':
      case 'cancel':
      case 'ended':
        return '';
      case 'max_duration':
        return '单次语音输入已到时长上限，已自动结束。';
      case 'daily_quota':
        return '今天的语音输入时长已经用完，已自动结束。';
      case 'budget_exhausted':
        return '今天平台的语音输入总量已经用完，已自动结束。';
      case 'idle':
        return '一段时间没有收到声音，语音输入已自动结束。';
    }
    return (serverMessage ?? '').trim();
  }

  /// 麦克风权限被拒绝时的说明。
  static const String microphoneDenied =
      '没有麦克风权限，语音输入用不了。可以到系统设置里为 AI Pilot 打开“麦克风”。';

  /// 应用切到后台时录音被系统停掉。
  static const String interrupted = '应用切到后台，语音输入已停止。';

  /// 把一句新定稿的话接到已有文字后面：中文直接接；两边都是英文 / 数字时中间补一个空格。
  static String join(String base, String next) {
    if (next.isEmpty) return base;
    if (base.isEmpty) return next;
    final last = base.codeUnitAt(base.length - 1);
    final first = next.codeUnitAt(0);
    bool wordy(int c) =>
        (c >= 0x30 && c <= 0x39) ||
        (c >= 0x41 && c <= 0x5a) ||
        (c >= 0x61 && c <= 0x7a);
    // 英文句末标点后面跟英文单词时也补空格（"Hello." + "World" → "Hello. World"）
    bool sentenceEnd(int c) =>
        c == 0x2e || c == 0x2c || c == 0x21 || c == 0x3f || c == 0x3b;
    final needsSpace =
        wordy(first) && (wordy(last) || sentenceEnd(last)) && last != 0x20;
    return needsSpace ? '$base $next' : '$base$next';
  }
}

typedef AipAsrSocketConnector =
    Future<WebSocket> Function(Uri url, Map<String, String> headers);

/// 一次语音输入的连接。
class AipAsrSession implements CloudAsrSession {
  AipAsrSession._(this._socket);

  /// 协议版本。
  static const int protocolVersion = 1;

  /// 每帧音频：16 kHz、16 位、单声道，200 毫秒 = 6400 字节。
  static const int sampleRate = 16000;
  static const int frameBytes = 6400;

  /// 连接、握手最多等多久。
  static const Duration connectTimeout = Duration(seconds: 10);

  /// 开始时最多等多久看有没有立刻被拒绝（凭证不对、没额度……）。
  /// 这段时间里没消息就先开始录音：音频服务端会先存着，一个字节不丢。
  static const Duration earlyVerdict = Duration(milliseconds: 1500);

  /// 发完 stop 之后最多等多久（服务端自己等识别后端最多 5 秒）。
  static const Duration finishTimeout = Duration(seconds: 8);

  /// 发了音频之后多久还没有 ready 就认为服务端没反应。
  static const Duration readyTimeout = Duration(seconds: 15);

  /// 每隔多久探一次连接还通不通（WebSocket 自带的 ping）。对面在下一次探之前没有回应，
  /// 就当连接已经断了（手机走出 Wi-Fi、切换网络时连接常常是“悄悄”断的，不探就发现不了）：
  /// 录音停下、已经出来的字留着、提示“连接断开”。
  /// 0.2.12：6 秒 → 10 秒。网络差时往返动辄好几秒，6 秒就把还活着的连接掐掉，后半句跟着丢；
  /// 松手后最多等 7 秒的定稿（见输入栏 holdFinalWait），悄悄断线也能在那之前被发现。
  /// 悄悄断线最晚约 25 秒被发现：探一次 10 秒 + 等回应 10 秒 + 系统关连接时再等对面 5 秒。
  static const Duration pingInterval = Duration(seconds: 10);

  /// 仅测试用：把上面的间隔改短。
  @visibleForTesting
  static Duration? debugPingInterval;

  /// 仅测试用：换掉建立 WebSocket 的方式。
  static AipAsrSocketConnector? debugConnector;

  // A successful WebSocket upgrade alone doesn't establish ASR access.
  static Future<void> checkAccess() async {
    final connection = await open();
    try {
      final ready = await Future.any([
        connection._ready.future.then((_) => true),
        connection._doneReason.future.then((_) => false),
      ]).timeout(readyTimeout, onTimeout: () => false);
      if (!ready) {
        throw connection.error ??
            AipAsrException('timeout', AipAsrText.error('timeout'));
      }
    } finally {
      await connection.cancel();
    }
  }

  final WebSocket _socket;
  final StreamController<String> _transcripts =
      StreamController<String>.broadcast();
  final Completer<void> _ready = Completer<void>();
  final Completer<String> _doneReason = Completer<String>();
  final Completer<AipAsrNotice> _autoEnded = Completer<AipAsrNotice>();
  final BytesBuilder _pending = BytesBuilder(copy: false);
  StreamSubscription<dynamic>? _subscription;
  Timer? _readyTimer;

  String _committed = '';
  String _partial = '';
  AipAsrException? _error;
  bool _stopSent = false;
  bool _cancelled = false;
  bool _closed = false;
  int framesSent = 0;
  int bytesSent = 0;

  /// 服务端在 ready 里给的：这一次最多能说多少秒、编号（反馈问题时用）。
  int? maxSeconds;
  String? sid;

  /// 已经定稿的文字 + 正在说的半句。
  String get text => AipAsrText.join(_committed, _partial);

  /// 服务端自动结束（时长到、额度用完、太久没声音）时完成。正常 stop / cancel 不会完成。
  Future<AipAsrNotice> get autoEnded => _autoEnded.future;

  /// 出过的错（没有就是 null）。
  AipAsrException? get error => _error;

  @override
  Stream<String> get partialTranscripts => _transcripts.stream;

  /// 这次要用的凭证：这台手机专用的 API 密钥（sk- 开头），优先 Claude 那把，没有就用 GPT 那把，
  /// 再没有就用 Grok 那把。
  /// 账号登录时 App 已经为本机建好了“AI Pilot · 手机 · Claude · 机型”这一把；密钥登录时就是
  /// 登录用的密钥。语音服务只拿它核验身份和余额，跟识别出来的文字最后发给哪个模型无关。
  /// 不用登录令牌——网关的会话绑定开不开都不影响语音输入。
  /// 一把可用的密钥都没有时返回空串（界面会给出说明，不去连服务器）。
  static String credential({AipSession? session}) {
    final override = debugCredential;
    if (override != null) return override();
    if (kAipSelfTest && AipConfig.debugAsrCredential.isNotEmpty) {
      return AipConfig.debugAsrCredential;
    }
    final s = session ?? AipSession.instance;
    final claude = s.keyFor(AipApp.claude).trim();
    if (claude.isNotEmpty) return claude;
    final gpt = s.keyFor(AipApp.gpt).trim();
    return gpt.isNotEmpty ? gpt : s.keyFor(AipApp.grok).trim();
  }

  /// 仅测试用：换掉取凭证的办法（用来试“一把密钥都没有”）。
  @visibleForTesting
  static String Function()? debugCredential;

  /// 现在有没有能用来做语音输入的凭证。
  static bool hasCredential({AipSession? session}) =>
      credential(session: session).isNotEmpty;

  /// 语音中转的地址。自检包可以用编译参数改接到局域网里的 mock，正式包不行。
  static Uri get endpoint => Uri.parse(
    kAipSelfTest && AipConfig.debugAsrUrl.isNotEmpty
        ? AipConfig.debugAsrUrl
        : AipConfig.asrUrl,
  );

  /// 开始一次语音输入：连上、发 start。被拒绝（[AipAsrException]）时在这里就抛出来，
  /// 这时还没开始录音。一把可用的密钥都没有时直接抛 no_key，不连服务器。
  static Future<AipAsrSession> open({
    AipSession? session,
    String lang = 'auto',
    String? appVersion,
    Uri? url,
    String Function()? credentialProvider,
  }) async {
    final token = credentialProvider != null
        ? credentialProvider()
        : credential(session: session);
    if (token.isEmpty) {
      throw AipAsrException('no_key', AipAsrText.error('no_key'));
    }
    // 版本号只用于服务端统计；取不到就不带
    final version = appVersion ?? await AipDevice.appVersion();
    final opened = await _connect(url ?? endpoint, token, lang, version);
    final early = await opened._earlyError();
    if (early == null) return opened;
    await opened._close();
    throw early;
  }

  static Future<AipAsrSession> _connect(
    Uri url,
    String token,
    String lang,
    String appVersion,
  ) async {
    final headers = {'Authorization': 'Bearer $token'};
    final WebSocket socket;
    // 每次都新建一个 HttpClient 交给 WebSocket，不用 dart:io 里那个全局共用的：
    // 新建的一定经过当前的网络白名单（全局那个是谁第一次用 WebSocket 时建的，建得早就不在闸内）。
    final client = HttpClient()..connectionTimeout = connectTimeout;
    try {
      final connector = debugConnector;
      socket =
          await (connector != null
                  ? connector(url, headers)
                  : WebSocket.connect(
                      url.toString(),
                      headers: headers,
                      customClient: client,
                    ))
              .timeout(connectTimeout);
    } on WebSocketException catch (_) {
      client.close(force: true);
      // 连上了服务器，但对面没有按 WebSocket 接（404 / 502 / 503：语音服务没在运行、
      // 连接数已满、还没上线……）。这不是用户的网络问题，别让人去检查网络。
      throw AipAsrException('unavailable', AipAsrText.error('unavailable'));
    } catch (_) {
      client.close(force: true);
      // 连不上、被白名单拦下、超时：当“网络不好”
      throw AipAsrException('network', AipAsrText.error('network'));
    }
    // 握手完成后连接已经交给 WebSocket，这个客户端用不着了
    client.close();
    socket.pingInterval = debugPingInterval ?? pingInterval;
    final session = AipAsrSession._(socket);
    session._subscription = socket.listen(
      session._onMessage,
      onError: (Object _) => session._onSocketClosed(),
      onDone: session._onSocketClosed,
    );
    socket.add(
      jsonEncode({
        'type': 'start',
        'v': protocolVersion,
        'format': 'pcm_s16le',
        'sample_rate': sampleRate,
        'channels': 1,
        'lang': lang,
        'client': {
          'app': 'aip-android',
          if (appVersion.isNotEmpty) 'ver': appVersion,
        },
      }),
    );
    return session;
  }

  /// 等一小会儿：服务端马上拒绝的话返回那个错误；ready 了或者到点了返回 null。
  Future<AipAsrException?> _earlyError() async {
    final verdict = Completer<AipAsrException?>();
    void settle(AipAsrException? value) {
      if (!verdict.isCompleted) verdict.complete(value);
    }

    final timer = Timer(earlyVerdict, () => settle(_error));
    unawaited(_ready.future.then((_) => settle(null), onError: (_) {}));
    unawaited(_doneReason.future.then((_) => settle(_error), onError: (_) {}));
    final result = await verdict.future;
    timer.cancel();
    return result ?? _error;
  }

  void _onMessage(dynamic message) {
    if (message is! String) return;
    final Map<String, dynamic> event;
    try {
      final decoded = jsonDecode(message);
      if (decoded is! Map<String, dynamic>) return;
      event = decoded;
    } catch (_) {
      return;
    }
    switch (event['type']) {
      case 'ready':
        _readyTimer?.cancel();
        final max = event['max_seconds'];
        if (max is num) maxSeconds = max.toInt();
        final id = event['sid'];
        if (id is String) sid = id;
        if (!_ready.isCompleted) _ready.complete();
      case 'partial':
        final value = event['text'];
        if (value is String) {
          _partial = value;
          _emit();
        }
      case 'final':
        final value = event['text'];
        if (value is String) {
          _committed = AipAsrText.join(_committed, value);
          _partial = '';
          _emit();
        }
      case 'done':
        final reason = event['reason'] is String
            ? event['reason'] as String
            : 'stop';
        // 取消的不要结果；其余情况下还没定稿的半句也算数（用户已经看到了）
        if (!_doneReason.isCompleted) _doneReason.complete(reason);
        final notice = AipAsrText.done(
          reason,
          serverMessage: event['message'] is String
              ? event['message'] as String
              : null,
        );
        if (!_stopSent && !_cancelled && !_autoEnded.isCompleted) {
          // 不是我们要求结束的：服务端自己结束了（时长到、额度用完、没声音、后端判断说完了）
          _autoEnded.complete(AipAsrNotice(reason, notice));
        }
      case 'error':
        final code = event['code'] is String ? event['code'] as String : '';
        final retry = event['retry_after_s'];
        _fail(
          AipAsrException(
            code.isEmpty ? 'internal' : code,
            AipAsrText.error(
              code,
              serverMessage: event['message'] is String
                  ? event['message'] as String
                  : null,
              retryAfter: retry is num ? retry.toInt() : null,
            ),
            retryAfterSeconds: retry is num ? retry.toInt() : null,
          ),
        );
      default:
        // 不认识的事件（以后可能加的 refined 等）一律忽略
        break;
    }
  }

  void _emit() {
    if (!_transcripts.isClosed) _transcripts.add(text);
  }

  void _fail(AipAsrException error) {
    if (_error != null) return;
    _error = error;
    _readyTimer?.cancel();
    if (!_doneReason.isCompleted) _doneReason.complete('error');
    // 已经在说话了：经文字流把错误交给上层（上层会停录音、保留文字、提示用户）
    if (!_transcripts.isClosed && !_cancelled) _transcripts.addError(error);
  }

  void _onSocketClosed() {
    _closed = true;
    _readyTimer?.cancel();
    if (_doneReason.isCompleted) return;
    // 没有 done 也没有 error 就断了
    if (_cancelled) {
      _doneReason.complete('cancel');
      return;
    }
    _fail(AipAsrException('disconnected', AipAsrText.error('disconnected')));
  }

  @override
  Future<void> addPcm16(Uint8List chunk) async {
    if (_closed || _stopSent || _cancelled || _error != null) return;
    if (chunk.isEmpty) return;
    _pending.add(chunk);
    if (_pending.length < frameBytes) return;
    // 上游录音出来的是 4096 字节一块，这里重新拼成 200 毫秒一帧
    final all = _pending.takeBytes();
    var offset = 0;
    while (all.length - offset >= frameBytes) {
      _sendFrame(Uint8List.sublistView(all, offset, offset + frameBytes));
      offset += frameBytes;
    }
    if (offset < all.length) _pending.add(Uint8List.sublistView(all, offset));
  }

  void _sendFrame(Uint8List frame) {
    if (_closed) return;
    try {
      _socket.add(frame);
      framesSent++;
      bytesSent += frame.length;
      if (!_ready.isCompleted && _readyTimer == null) {
        _readyTimer = Timer(readyTimeout, () {
          if (!_ready.isCompleted) {
            _fail(AipAsrException('timeout', AipAsrText.error('timeout')));
            unawaited(_close());
          }
        });
      }
    } catch (_) {}
  }

  /// 把最后不满一帧的音频也发出去（字节数必须是偶数）。
  void _flushPending() {
    if (_pending.isEmpty) return;
    final rest = _pending.takeBytes();
    final even = rest.length - (rest.length % 2);
    if (even > 0) _sendFrame(Uint8List.sublistView(rest, 0, even));
  }

  /// 说完了：发 stop，等最后的 final 和 done，返回全部文字。
  /// 等不到（超时、断线）就返回已经拿到的文字，不抛错——用户说的话不能丢。
  @override
  Future<String> finish() async {
    if (_error != null) throw _error!;
    if (!_doneReason.isCompleted && !_closed) {
      _flushPending();
      _stopSent = true;
      try {
        _socket.add(jsonEncode({'type': 'stop'}));
      } catch (_) {}
      await _doneReason.future.timeout(
        finishTimeout,
        onTimeout: () => 'timeout',
      );
    }
    final result = text.trim();
    await _close();
    // 发了 stop 之后才出的错：有文字就把文字交回去，没有文字才报错
    if (_error != null && result.isEmpty) throw _error!;
    return result;
  }

  /// 不要结果了：发 cancel，关连接。
  @override
  Future<void> cancel() async {
    if (_cancelled) return;
    _cancelled = true;
    _readyTimer?.cancel();
    if (!_closed && !_doneReason.isCompleted) {
      try {
        _socket.add(jsonEncode({'type': 'cancel'}));
      } catch (_) {}
    }
    await _close();
  }

  Future<void> _close() async {
    _readyTimer?.cancel();
    if (!_doneReason.isCompleted) {
      _doneReason.complete(_cancelled ? 'cancel' : 'closed');
    }
    final wasClosed = _closed;
    _closed = true;
    try {
      if (!wasClosed) {
        // 不等对面的关闭确认（网络不好时会卡很久）
        unawaited(
          _socket
              .close(WebSocketStatus.normalClosure)
              .catchError((Object _) {}),
        );
      }
    } catch (_) {}
    // 取消订阅之后就不会再有消息进来；不等它返回的那个 Future
    // （和上面关连接一样，没有必要等，等了也不会多做什么）
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
    if (!_transcripts.isClosed) unawaited(_transcripts.close());
  }
}
