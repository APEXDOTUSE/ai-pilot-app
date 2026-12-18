// 和真实平台联调用，平时跳过。只有设了环境变量 AIP_LIVE_PLATFORM=1 才会发请求：
// 以调试包的包名（带 .selftest 后缀，平台单独标记、不进统计）、未登录状态，
// 发一条 start 和一条 check，打印平台的回应。不带任何账号或密钥。
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/aip_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _Recording extends http.BaseClient {
  final http.Client _inner = http.Client();
  final List<String> lines = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final res = await _inner.send(request);
    final bytes = await res.stream.toBytes();
    final body = (request as http.Request).body;
    lines.add(
      '${request.method} ${request.url} event=${jsonDecode(body)['event']} '
      '-> ${res.statusCode} ${utf8.decode(bytes, allowMalformed: true)}',
    );
    return http.StreamedResponse(
      Stream.value(bytes),
      res.statusCode,
      headers: res.headers,
      request: request,
    );
  }
}

class _Env extends AipTelemetryEnv {
  @override
  Future<Map<String, dynamic>> appInfo() async => {
    'version': '0.1.3',
    'version_code': 2004,
    'package': 'cc.claudegpt.aipilot.selftest',
    'abi': 'arm64-v8a',
    'installer': null,
    'first_install_at': null,
  };

  @override
  Future<Map<String, dynamic>> deviceInfo() async => {
    'os': 'android',
    'os_version': '13',
    'sdk': 33,
    'brand': 'devtest',
    'manufacturer': 'DevTest',
    'model': 'DevMachine (protocol test, not a phone)',
    'abis': ['arm64-v8a'],
    'locale': 'zh-CN',
    'tz': 'Asia/Shanghai',
  };

  @override
  Future<String> netType() async => 'other';

  @override
  AipModelRef? currentModel() => null;

  @override
  AipSession? get session => null;
}

void main() {
  final live = Platform.environment['AIP_LIVE_PLATFORM'] == '1';

  test('真实平台：调试包名、未登录的 start 和 check', () async {
    final client = _Recording();
    final t = AipTelemetry(
      env: _Env(),
      store: MemoryAipTelemetryStore(),
      client: client,
    );
    await t.init();
    await t.reportStart();
    final checked = await t.check();
    for (final line in client.lines) {
      // ignore: avoid_print
      print('LIVE $line');
    }
    // ignore: avoid_print
    print(
      'LIVE lastOk=${t.lastOkAt != null} checked=$checked '
      'dropped=${t.lastDropped} candidate=${t.candidate?.version}',
    );
    expect(client.lines, hasLength(2));
    expect(t.lastOkAt, isNotNull);
    expect(t.lastDropped, isNull);
  }, skip: live ? false : '只在 AIP_LIVE_PLATFORM=1 时运行');
}
