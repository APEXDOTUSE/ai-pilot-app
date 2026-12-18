// 测试用的假语音中转（协议见 aip-asr/docs/protocol.md）：本机起一个 WebSocket 服务，
// 把发往正式地址 wss://claude-gpt.cc/aip-asr/v1/stream 的连接改接过来（和别的测试改接假网关同一个办法），
// 所以被测的代码用的就是正式地址，网络白名单照常生效。每条连接怎么回由测试自己写。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/aip/aip_network_guard.dart';

class FakeAsrConnection {
  FakeAsrConnection(this.socket, this.authorization, this.path);
  final WebSocket socket;
  final String? authorization;
  final String path;

  /// 收到的文本消息（解析后的 JSON），按顺序。
  final List<Map<String, dynamic>> texts = <Map<String, dynamic>>[];

  /// 收到的每个音频帧的字节数，按顺序。
  final List<int> frames = <int>[];
  final StreamController<void> _changed = StreamController<void>.broadcast();
  bool closed = false;
  int? closeCode;

  void send(Map<String, dynamic> event) {
    if (!closed) socket.add(jsonEncode(event));
  }

  void ready({int maxSeconds = 60}) => send({
    'type': 'ready',
    'v': 1,
    'sid': 'test-sid',
    'max_seconds': maxSeconds,
    'quota_left_seconds': 3600,
  });
  int _seq = 0;
  void partial(int sentence, String text) => send({
    'type': 'partial',
    'seq': ++_seq,
    'sentence': sentence,
    'text': text,
  });
  void finalText(int sentence, String text) => send({
    'type': 'final',
    'seq': ++_seq,
    'sentence': sentence,
    'text': text,
  });
  Future<void> done(String reason, {String? message}) async {
    send({
      'type': 'done',
      'reason': reason,
      'audio_ms': frames.length * 200,
      'sentences': 0,
      'message': ?message,
    });
    await close(1000);
  }

  Future<void> error(String code, int closeWith, {int? retryAfter}) async {
    send({
      'type': 'error',
      'code': code,
      'message': '服务端给的说明（$code）',
      'retry_after_s': ?retryAfter,
    });
    await close(closeWith);
  }

  Future<void> close([int code = 1000]) async {
    if (closed) return;
    closed = true;
    // dart:io 不让用 1004～1006、1012～1015 这些保留的关闭码；App 本来也不看关闭码（只看 error 里的 code）
    final allowed =
        (code >= 1000 && code <= 1003) ||
        (code >= 1007 && code <= 1011) ||
        code >= 3000;
    await socket.close(allowed ? code : 1011).catchError((Object _) => null);
  }

  /// 等到条件成立（每收到一条消息检查一次）。
  Future<void> until(bool Function() condition, {int seconds = 5}) async {
    final deadline = DateTime.now().add(Duration(seconds: seconds));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('假语音中转等不到预期的消息：texts=$texts frames=$frames');
      }
      await _changed.stream.first.timeout(
        const Duration(milliseconds: 200),
        onTimeout: () {},
      );
    }
  }

  Future<Map<String, dynamic>> text(String type, {int seconds = 5}) async {
    await until(() => texts.any((t) => t['type'] == type), seconds: seconds);
    return texts.firstWhere((t) => t['type'] == type);
  }
}

class FakeAsrServer {
  FakeAsrServer._(this._server, this._onConnection);
  final HttpServer _server;
  final Future<void> Function(FakeAsrConnection connection) _onConnection;
  final List<FakeAsrConnection> connections = <FakeAsrConnection>[];

  /// 不为空时握手直接以这个 HTTP 状态失败（模拟 503 连接数已满等）。
  int? handshakeStatus;
  HttpOverrides? _previous;

  int get port => _server.port;

  static Future<FakeAsrServer> start(
    Future<void> Function(FakeAsrConnection connection) onConnection,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = FakeAsrServer._(server, onConnection);
    server.listen((request) async {
      final status = fake.handshakeStatus;
      if (status != null ||
          request.uri.path != '/aip-asr/v1/stream' ||
          !WebSocketTransformer.isUpgradeRequest(request)) {
        request.response.statusCode = status ?? 404;
        await request.response.close();
        return;
      }
      final authorization = request.headers.value('authorization');
      final socket = await WebSocketTransformer.upgrade(request);
      final connection = FakeAsrConnection(
        socket,
        authorization,
        request.uri.toString(),
      );
      fake.connections.add(connection);
      socket.listen(
        (message) {
          if (message is String) {
            try {
              connection.texts.add(jsonDecode(message) as Map<String, dynamic>);
            } catch (_) {}
          } else if (message is List<int>) {
            connection.frames.add(message.length);
          }
          connection._changed.add(null);
        },
        onDone: () {
          connection.closed = true;
          connection.closeCode = socket.closeCode;
          connection._changed.add(null);
        },
        onError: (Object _) {
          connection.closed = true;
          connection._changed.add(null);
        },
      );
      unawaited(
        fake._onConnection(connection).catchError((Object e) {
          // 让测试看到脚本里的错误
          stderr.writeln('fake asr handler failed: $e');
        }),
      );
    });
    return fake;
  }

  /// 装上：网络白名单照常生效，发往网关的连接改接到这个假服务。
  void install() {
    _previous = HttpOverrides.current;
    HttpOverrides.global = AipHttpOverrides();
    AipNetworkGuard.blockedHosts.clear();
    AipNetworkGuard.debugGatewayConnector = (url) =>
        Socket.startConnect(InternetAddress.loopbackIPv4, port);
  }

  Future<void> close() async {
    AipNetworkGuard.debugGatewayConnector = null;
    HttpOverrides.global = _previous;
    for (final c in connections) {
      await c.close();
    }
    await _server.close(force: true);
  }

  Future<FakeAsrConnection> connection(int index, {int seconds = 5}) async {
    final deadline = DateTime.now().add(Duration(seconds: seconds));
    while (connections.length <= index) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('没有等到第 ${index + 1} 条连接');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return connections[index];
  }
}
