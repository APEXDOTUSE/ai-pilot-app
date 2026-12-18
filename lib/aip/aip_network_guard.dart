// 网络白名单：这个 App 只允许连接我们的网关（和本机回环地址）。
//
// 上游代码里有大量第三方地址（其他服务商、搜索服务、更新检查、在线字体、头像、
// 图表渲染服务……）。界面入口已经收起，这里再加一道总闸：所有经 dart:io HttpClient
// 发出的连接（package:http、dio、Image.network、WebSocket 都走它）在建立连接之前
// 检查主机名，不在白名单里的直接拒绝。重定向到别的主机同样会被拒绝。
//
// 不经过 HttpClient 的只有 WebView 和裸 Socket，见 REPORT.md 的核对清单。
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'aip_config.dart';

class AipBlockedHostException extends SocketException {
  AipBlockedHostException(String host)
    : super('已阻止连接到 $host：本应用只连接 ${AipConfig.gatewayHost}');
}

const bool _selfTestBuild = bool.fromEnvironment('AIP_SELFTEST');
final String _debugAsrHost = AipConfig.debugAsrUrl.isEmpty
    ? ''
    : (Uri.tryParse(AipConfig.debugAsrUrl)?.host ?? '').toLowerCase();

abstract final class AipNetworkGuard {
  /// 被拒绝过的主机名（只在内存里，给测试看）。
  static final Set<String> blockedHosts = <String>{};

  /// 实际建立过连接的主机名（只在内存里，给测试看）。
  static final Set<String> connectedHosts = <String>{};

  /// 建立连接时拿到的地址（只在内存里，给测试看；最多留 50 条）。
  static final List<Uri> connectedUrls = <Uri>[];

  /// 实际去连的端口：地址里没写（为 0）时按协议补默认端口。
  static int effectivePort(Uri url) => url.port != 0
      ? url.port
      : (url.isScheme('https') || url.isScheme('wss') ? 443 : 80);

  /// 仅测试用：把发往网关的连接改接到本机的假网关。
  /// 这样测试可以用和正式版完全一样的地址（https://claude-gpt.cc/...）跑通全流程，
  /// 而不发出任何真实请求。正式运行时始终为空。
  @visibleForTesting
  static Future<ConnectionTask<Socket>> Function(Uri url)?
  debugGatewayConnector;

  static bool isAllowedHost(String host) {
    final h = host.toLowerCase().replaceAll(RegExp(r'^\[|\]$'), '');
    if (h == AipConfig.gatewayHost) return true;
    if (h == 'localhost') return true;
    // 仅自检包：语音输入联调用的局域网 mock（见 AipConfig.debugAsrUrl）。
    // 这两个都是编译时常量，正式包里是 false / 空串，这一行整个不存在。
    if (_selfTestBuild && _debugAsrHost.isNotEmpty && h == _debugAsrHost) {
      return true;
    }
    final ip = InternetAddress.tryParse(h);
    return ip != null && ip.isLoopback;
  }

  static void check(String host) {
    if (isAllowedHost(host)) return;
    blockedHosts.add(host.toLowerCase());
    throw AipBlockedHostException(host);
  }

  /// 装上总闸。main() 最开始调用一次。
  static void install() {
    HttpOverrides.global = AipHttpOverrides();
  }
}

class AipHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      AipGuardedHttpClient(super.createHttpClient(context), context);

  /// 不读环境变量里的代理：只直连。
  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      'DIRECT';
}

typedef AipConnectionFactory =
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    );

/// 包一层 HttpClient：发请求前、建连接前都检查主机名。
/// 调用方后来再设 connectionFactory / findProxy / 放宽证书校验都不起作用。
class AipGuardedHttpClient implements HttpClient {
  AipGuardedHttpClient(this._inner, this._context) {
    _inner.findProxy = (_) => 'DIRECT';
    _inner.connectionFactory = _connect;
  }

  final HttpClient _inner;
  final SecurityContext? _context;

  Future<ConnectionTask<Socket>> _connect(
    Uri url,
    String? proxyHost,
    int? proxyPort,
  ) {
    // 连接的真实目的地：直连时是 url 的主机
    try {
      AipNetworkGuard.check(url.host);
    } on AipBlockedHostException catch (e) {
      return Future<ConnectionTask<Socket>>.error(e);
    }
    final host = url.host.toLowerCase();
    AipNetworkGuard.connectedHosts.add(host);
    AipNetworkGuard.connectedUrls.add(url);
    final debug = AipNetworkGuard.debugGatewayConnector;
    if (debug != null && host == AipConfig.gatewayHost) return debug(url);
    final secure = url.isScheme('https') || url.isScheme('wss');
    // 没写端口的 wss:// / ws:// 地址，Dart 给出的端口是 0（WebSocket 换成 https 时也把 0 带过来），
    // 这里按协议补上默认端口。
    final port = AipNetworkGuard.effectivePort(url);
    if (AipNetworkGuard.connectedUrls.length > 50) {
      AipNetworkGuard.connectedUrls.removeAt(0);
    }
    if (secure) {
      return SecureSocket.startConnect(url.host, port, context: _context);
    }
    return Socket.startConnect(url.host, port);
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    try {
      AipNetworkGuard.check(url.host);
    } on AipBlockedHostException catch (e) {
      return Future<HttpClientRequest>.error(e);
    }
    return _inner.openUrl(method, url);
  }

  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) {
    try {
      AipNetworkGuard.check(host);
    } on AipBlockedHostException catch (e) {
      return Future<HttpClientRequest>.error(e);
    }
    return _inner.open(method, host, port, path);
  }

  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      open('GET', host, port, path);
  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);
  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      open('POST', host, port, path);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);
  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      open('PUT', host, port, path);
  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('PUT', url);
  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      open('DELETE', host, port, path);
  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('DELETE', url);
  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      open('PATCH', host, port, path);
  @override
  Future<HttpClientRequest> patchUrl(Uri url) => openUrl('PATCH', url);
  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      open('HEAD', host, port, path);
  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('HEAD', url);

  /// 调用方自定义的连接方式（上游只在走 SOCKS 代理时用）一律不采用：
  /// 连接只由这里按白名单直连建立。
  @override
  set connectionFactory(AipConnectionFactory? f) {}

  /// 代理一律不用（代理设置这一版已收起）。
  @override
  set findProxy(String Function(Uri url)? f) {}

  /// 证书校验不允许放宽。
  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) {}

  @override
  set authenticate(
    Future<bool> Function(Uri url, String scheme, String? realm)? f,
  ) => _inner.authenticate = f;

  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)?
    f,
  ) => _inner.authenticateProxy = f;

  @override
  set keyLog(Function(String line)? callback) {}

  @override
  void addCredentials(
    Uri url,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addCredentials(url, realm, credentials);

  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addProxyCredentials(host, port, realm, credentials);

  @override
  bool get autoUncompress => _inner.autoUncompress;
  @override
  set autoUncompress(bool v) => _inner.autoUncompress = v;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? v) => _inner.connectionTimeout = v;

  @override
  Duration get idleTimeout => _inner.idleTimeout;
  @override
  set idleTimeout(Duration v) => _inner.idleTimeout = v;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? v) => _inner.maxConnectionsPerHost = v;

  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? v) => _inner.userAgent = v;

  @override
  void close({bool force = false}) => _inner.close(force: force);
}
