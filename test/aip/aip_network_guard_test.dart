import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  test('白名单只有网关和本机回环', () {
    expect(AipNetworkGuard.isAllowedHost('claude-gpt.cc'), isTrue);
    expect(AipNetworkGuard.isAllowedHost('CLAUDE-GPT.CC'), isTrue);
    expect(AipNetworkGuard.isAllowedHost('127.0.0.1'), isTrue);
    expect(AipNetworkGuard.isAllowedHost('localhost'), isTrue);
    expect(AipNetworkGuard.isAllowedHost('[::1]'), isTrue);

    for (final host in [
      'api.claude-gpt.cc',
      'claude-gpt.cc.evil.example',
      'evil-claude-gpt.cc',
      'api.openai.com',
      'api.anthropic.com',
      'kelivo.psycheas.top',
      'api.psycheas.top',
      'models.dev',
      'fonts.googleapis.com',
      'www.plantuml.com',
      'github.com',
      '192.168.1.10',
      '10.0.0.1',
      '',
    ]) {
      expect(AipNetworkGuard.isAllowedHost(host), isFalse, reason: host);
    }
    expect(AipConfig.gatewayHost, 'claude-gpt.cc');
  });

  group('装上总闸之后', () {
    late HttpServer server;
    HttpOverrides? previous;

    setUp(() async {
      previous = HttpOverrides.current;
      HttpOverrides.global = AipHttpOverrides();
      AipNetworkGuard.blockedHosts.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (req.uri.path == '/redirect') {
          req.response.statusCode = 302;
          req.response.headers.set('location', 'http://third-party.example/x');
        } else {
          req.response.write('ok');
        }
        await req.response.close();
      });
    });

    tearDown(() async {
      HttpOverrides.global = previous;
      await server.close(force: true);
    });

    test('本机回环可以连（mock 测试和本地回调用）', () async {
      final res = await http.get(
        Uri.parse('http://127.0.0.1:${server.port}/hello'),
      );
      expect(res.body, 'ok');
    });

    test('package:http 连第三方主机：建立连接之前就被拒绝', () async {
      await expectLater(
        http.get(Uri.parse('https://api.openai.com/v1/models')),
        throwsA(isA<Exception>()),
      );
      expect(AipNetworkGuard.blockedHosts, contains('api.openai.com'));
    });

    test('dart:io HttpClient 直接用也被拒绝', () async {
      final client = HttpClient();
      await expectLater(
        client.getUrl(Uri.parse('https://kelivo.psycheas.top/update.json')),
        throwsA(isA<AipBlockedHostException>()),
      );
      await expectLater(
        client.open('GET', 'models.dev', 443, '/api.json'),
        throwsA(isA<AipBlockedHostException>()),
      );
      client.close(force: true);
      expect(
        AipNetworkGuard.blockedHosts,
        containsAll(['kelivo.psycheas.top', 'models.dev']),
      );
    });

    test('调用方自己设 connectionFactory / findProxy / 放宽证书校验都绕不过去', () async {
      final client = HttpClient();
      var factoryCalled = false;
      client.connectionFactory = (uri, proxyHost, proxyPort) {
        factoryCalled = true;
        return Socket.startConnect('127.0.0.1', server.port);
      };
      client.findProxy = (_) => 'PROXY 127.0.0.1:${server.port}';
      client.badCertificateCallback = (_, _, _) => true;
      await expectLater(
        client.getUrl(Uri.parse('http://third-party.example/')),
        throwsA(isA<AipBlockedHostException>()),
      );
      expect(factoryCalled, isFalse);
      client.close(force: true);
    });

    test('从允许的主机重定向到第三方主机：被拒绝', () async {
      final client = HttpClient();
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/redirect'),
      );
      await expectLater(req.close(), throwsA(isA<Exception>()));
      client.close(force: true);
      expect(AipNetworkGuard.blockedHosts, contains('third-party.example'));
    });

    test('WebSocket 连第三方主机：被拒绝', () async {
      // dart:io 的 WebSocket 内部共用一个静态 HttpClient，第一次用时才创建。
      // 测试框架自己在装总闸之前就用过 WebSocket，所以这里显式给一个新建的；
      // 在 App 里总闸是 main() 的第一步，那个静态客户端创建时已经在闸内。
      final client = HttpClient();
      await expectLater(
        WebSocket.connect(
          'wss://third-party.example/mcp',
          customClient: client,
        ),
        throwsA(isA<AipBlockedHostException>()),
      );
      client.close(force: true);
      expect(AipNetworkGuard.blockedHosts, contains('third-party.example'));
    });

    test('没写端口的 wss:// 地址（正式的中转地址）：按 443 去连，不是 0 号端口', () async {
      // dart:io 把 wss 换成 https 时会把“没写端口”变成端口 0
      final asSeenByGuard = Uri(
        scheme: 'https',
        host: 'claude-gpt.cc',
        port: Uri.parse('wss://claude-gpt.cc/aip-relay/v1/ws').port,
        path: '/aip-relay/v1/ws',
      );
      expect(asSeenByGuard.port, 0);
      expect(AipNetworkGuard.effectivePort(asSeenByGuard), 443);
      expect(
        AipNetworkGuard.effectivePort(Uri.parse('http://claude-gpt.cc:0/x')),
        80,
      );
      expect(
        AipNetworkGuard.effectivePort(Uri.parse('https://claude-gpt.cc:8443/')),
        8443,
      );

      // 经总闸真的连一次：发往网关的连接改接到本机，握手能走到服务端
      AipNetworkGuard.connectedUrls.clear();
      Uri? seen;
      AipNetworkGuard.debugGatewayConnector = (url) {
        seen = url;
        return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
      };
      addTearDown(() => AipNetworkGuard.debugGatewayConnector = null);
      final client = HttpClient();
      // 本机这个服务不是 WebSocket 也不是 TLS，握手必然失败；这里只关心总闸放行并且去连了
      await expectLater(
        WebSocket.connect(
          'wss://claude-gpt.cc/aip-relay/v1/ws',
          customClient: client,
        ),
        throwsA(anything),
      );
      client.close(force: true);
      expect(seen, isNotNull);
      expect(seen!.host, 'claude-gpt.cc');
      expect(AipNetworkGuard.effectivePort(seen!), 443);
      expect(AipNetworkGuard.blockedHosts, isEmpty);
    });

    test('正常请求不受影响（请求头、正文照常）', () async {
      final client = HttpClient();
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${server.port}/echo'),
      );
      req.headers.set('x-test', '1');
      req.write(jsonEncode({'a': 1}));
      final res = await req.close();
      expect(await utf8.decodeStream(res), 'ok');
      client.close();
    });
  });
}
