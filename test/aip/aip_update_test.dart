// 应用更新的测试：平台和下载地址都是内存里的假服务器，安装器是假的，不发任何真实请求。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_telemetry.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/aip_update.dart';
import 'package:Kelivo/aip/pages/aip_update_ui.dart';
import 'package:Kelivo/shared/widgets/snackbar.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const int _size = 5242880 + 4321; // 协议规定安装包至少 5MB
const String _pkgPath = '/aip-report/mobile/pkg/2008/AI-Pilot-arm64-v8a.apk';

class _Env extends AipTelemetryEnv {
  String net = 'wifi';
  int versionCode = 2007;

  @override
  Future<Map<String, dynamic>> appInfo() async => {
    'version': '0.1.6',
    'version_code': versionCode,
    'package': 'cc.claudegpt.aipilot',
    'abi': 'arm64-v8a',
    'installer': null,
    'first_install_at': null,
  };

  @override
  Future<Map<String, dynamic>> deviceInfo() async => {
    'os': 'android',
    'os_version': '13',
    'sdk': 33,
    'brand': 'google',
    'manufacturer': 'Google',
    'model': 'Pixel 4 XL',
    'abis': ['arm64-v8a'],
    'locale': 'zh-CN',
    'tz': 'Asia/Shanghai',
  };

  @override
  Future<String> netType() async => net;

  @override
  AipModelRef? currentModel() => null;

  @override
  AipSession? get session => null;
}

/// 假服务器：上报接口 + 安装包下载（支持 Range）。
class _Server {
  _Server() {
    final b = Uint8List(_size);
    for (var i = 0; i < _size; i++) {
      b[i] = (i * 31 + (i >> 8)) & 0xff;
    }
    apk = b;
    sha = sha256.convert(b).toString();
    update = offer();
  }

  late final Uint8List apk;
  late final String sha;
  Map<String, dynamic>? update;
  final List<Map<String, dynamic>> pings = [];
  final List<http.BaseRequest> gets = [];

  /// 接下来几次下载请求的状态码（0 = 正常发文件）；用完后都正常。
  final List<int> statuses = [];
  Map<String, String> errorHeaders = {};
  String errorBody = '{}';

  /// 接下来几次下载请求各发多少字节后断线（0 = 发完）。
  final List<int> cutAfter = [];
  bool ignoreRange = false;
  String? redirectTo;
  Uint8List? serve; // 实际发出去的内容（默认就是 apk）
  Completer<void>? gate; // 不为空时，发完第一块就等它
  Completer<void>? postGate; // 不为空时，上报请求等它放行才回
  int postStatus = 200;

  Map<String, dynamic> offer({bool mandatory = false, int code = 2008}) => {
    'version': '0.1.7',
    'version_code': code,
    'abi': 'arm64-v8a',
    'size': _size,
    'sha256': sha,
    'notes': '改进了应用更新。',
    'mandatory': mandatory,
    'min_sdk': 24,
    'url': '/aip-report/mobile/pkg/$code/AI-Pilot-arm64-v8a.apk',
  };

  List<String> get steps => [
    for (final p in pings)
      if (p['event'] == 'update') '${(p['extra'] as Map)['step']}',
  ];

  Map<String, dynamic> last(String step) => Map<String, dynamic>.from(
    pings.lastWhere(
          (p) => p['event'] == 'update' && (p['extra'] as Map)['step'] == step,
        )['extra']
        as Map,
  );

  Stream<List<int>> _body(Uint8List data, int from, int cut) async* {
    const chunk = 256 * 1024;
    var sent = 0;
    for (var i = from; i < data.length; i += chunk) {
      final end = i + chunk > data.length ? data.length : i + chunk;
      var piece = data.sublist(i, end);
      if (cut > 0 && sent + piece.length >= cut) {
        yield piece.sublist(0, cut - sent);
        throw const SocketException('connection reset');
      }
      yield piece;
      sent += piece.length;
      final g = gate;
      if (g != null) {
        gate = null;
        await g.future;
      }
    }
  }

  http.Client client() => MockClient.streaming((req, body) async {
    if (req.method == 'POST') {
      final j = jsonDecode(await body.bytesToString()) as Map<String, dynamic>;
      pings.add(j);
      final pg = postGate;
      if (pg != null) {
        postGate = null;
        await pg.future;
      }
      if (postStatus != 200) {
        return http.StreamedResponse(
          Stream.value(utf8.encode('{"error":"x"}')),
          postStatus,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.StreamedResponse(
        Stream.value(
          utf8.encode(
            jsonEncode({
              'ok': true,
              'next_ping_s': 86400,
              'enabled': true,
              'update': update,
            }),
          ),
        ),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    gets.add(req);
    if (redirectTo != null) {
      return http.StreamedResponse(
        const Stream.empty(),
        302,
        headers: {'location': redirectTo!},
      );
    }
    final status = statuses.isEmpty ? 0 : statuses.removeAt(0);
    if (status != 0) {
      return http.StreamedResponse(
        Stream.value(utf8.encode(errorBody)),
        status,
        headers: errorHeaders,
      );
    }
    final data = serve ?? apk;
    final cut = cutAfter.isEmpty ? 0 : cutAfter.removeAt(0);
    final range = req.headers['Range'];
    if (range != null && !ignoreRange) {
      final from = int.parse(
        RegExp(r'^bytes=(\d+)-$').firstMatch(range)!.group(1)!,
      );
      return http.StreamedResponse(
        _body(data, from, cut),
        206,
        headers: {
          'content-range': 'bytes $from-${data.length - 1}/${data.length}',
        },
      );
    }
    return http.StreamedResponse(_body(data, 0, cut), 200);
  });
}

class _Device implements AipUpdatePlatform {
  _Device(this.dir);
  final Directory dir;
  bool allowed = true;
  int? free;
  final List<String> installs = [];
  int settingsOpened = 0;

  @override
  void Function(int status, String? message)? onInstallResult;

  @override
  Future<Directory> updateDir() async => Directory('${dir.path}/update');

  @override
  Future<int?> freeBytes(String path) async => free;

  @override
  Future<bool> canInstall() async => allowed;

  @override
  Future<void> openInstallSettings() async => settingsOpened++;

  @override
  Future<void> install(String apkPath) async => installs.add(apkPath);
}

class _Rig {
  _Rig(this.tmp) : device = _Device(tmp);
  final Directory tmp;
  final _Server server = _Server();
  final _Env env = _Env();
  final _Device device;
  final MemoryAipTelemetryStore tStore = MemoryAipTelemetryStore();
  final MemoryAipTelemetryStore uStore = MemoryAipTelemetryStore();
  DateTime clock = DateTime.utc(2026, 11, 27, 8);
  late AipTelemetry telemetry;
  late AipUpdater updater;

  File get apk => File('${tmp.path}/update/2008-arm64-v8a.apk');
  File get part => File('${apk.path}.part');
  File get side => File('${part.path}.sha256');

  /// 启动一次应用：上报模块和更新模块都从各自的存储里恢复。
  Future<void> boot({bool check = true}) async {
    telemetry = AipTelemetry(
      env: env,
      store: tStore,
      client: server.client(),
      now: () => clock,
    );
    await telemetry.init();
    updater = AipUpdater(
      telemetry: telemetry,
      platform: device,
      store: uStore,
      client: server.client(),
      now: () => clock,
      retryDelays: const [Duration(milliseconds: 5), Duration(milliseconds: 5)],
      stallTimeout: const Duration(seconds: 3),
    );
    await updater.init();
    if (check) await this.check();
  }

  /// 过一会儿再检查一次更新。
  Future<bool> check({Duration after = const Duration(seconds: 11)}) async {
    clock = clock.add(after);
    final ok = await updater.check();
    await settle();
    return ok;
  }

  Future<void> settle() async {
    for (var i = 0; i < 3; i++) {
      await updater.settle();
      await telemetry.idle();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> run({bool allowCellular = false}) async {
    await updater.start(allowCellular: allowCellular);
    await settle();
  }
}

void main() {
  late Directory tmp;
  late _Rig rig;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('aip_update_test');
    rig = _Rig(tmp);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('从头下载：不带 Range，大小和 sha256 都对才交给安装器，每一步都上报', () async {
    await rig.boot();
    final u = rig.updater;
    expect(u.candidate?.versionCode, 2008);
    expect(u.phase, AipUpdatePhase.available);
    u.markOffered();
    u.markOffered();
    await rig.run();

    expect(rig.server.gets, hasLength(1));
    expect(
      rig.server.gets.single.url.toString(),
      'https://claude-gpt.cc$_pkgPath',
    );
    expect(rig.server.gets.single.headers.containsKey('Range'), isFalse);
    expect(rig.device.installs, [rig.apk.path]);
    expect(await rig.apk.length(), _size);
    expect(await rig.part.exists(), isFalse);
    expect(await rig.side.exists(), isFalse);
    expect(u.phase, AipUpdatePhase.installing);
    expect(rig.server.steps, [
      'offered',
      'download_start',
      'download_done',
      'install_prompt',
    ]);
    expect(rig.server.last('offered'), {
      'step': 'offered',
      'to_code': 2008,
      'mandatory': false,
    });
    final start = rig.server.last('download_start');
    expect(start['conn'], 'wifi');
    expect(start['resumed'], false);
    expect(rig.server.last('download_done')['bytes'], _size);
    expect(rig.server.last('install_prompt')['unknown_sources'], false);
    // 更新过程的上报里没有下载地址之外的东西：不带密钥和账号
    final sent = jsonEncode(
      rig.server.pings.where((p) => p['event'] == 'update').toList(),
    );
    expect(sent.contains('sk-'), isFalse);
  });

  test('续传：只用规范写法的 Range，从已下载的字节数接着下', () async {
    await rig.boot();
    await rig.part.create(recursive: true);
    await rig.part.writeAsBytes(rig.server.apk.sublist(0, 1000000));
    await rig.side.writeAsString(rig.server.sha);
    await rig.run();

    expect(rig.server.gets.single.headers['Range'], 'bytes=1000000-');
    expect(rig.server.last('download_start')['resumed'], true);
    expect(
      sha256.convert(await rig.apk.readAsBytes()).toString(),
      rig.server.sha,
    );
    expect(rig.device.installs, hasLength(1));
  });

  test('半截文件对应的不是这个安装包：删掉，从头下', () async {
    await rig.boot();
    await rig.part.create(recursive: true);
    await rig.part.writeAsBytes(List<int>.filled(500000, 7));
    await rig.side.writeAsString('0' * 64);
    await rig.run();

    expect(rig.server.gets.single.headers.containsKey('Range'), isFalse);
    expect(
      sha256.convert(await rig.apk.readAsBytes()).toString(),
      rig.server.sha,
    );
  });

  test('带了 Range 但服务器回 200：从头写；回 416：删掉重下', () async {
    await rig.boot();
    await rig.part.create(recursive: true);
    await rig.part.writeAsBytes(rig.server.apk.sublist(0, 700000));
    await rig.side.writeAsString(rig.server.sha);
    rig.server.ignoreRange = true;
    await rig.run();
    expect(rig.server.gets.single.headers['Range'], 'bytes=700000-');
    expect(await rig.apk.length(), _size);
    expect(
      sha256.convert(await rig.apk.readAsBytes()).toString(),
      rig.server.sha,
    );

    // 416
    await rig.apk.delete();
    rig.server
      ..ignoreRange = false
      ..gets.clear()
      ..statuses.add(416);
    await rig.part.writeAsBytes(rig.server.apk.sublist(0, 700000));
    await rig.side.writeAsString(rig.server.sha);
    await rig.run();
    expect(rig.server.gets, hasLength(2));
    expect(rig.server.gets[0].headers['Range'], 'bytes=700000-');
    expect(rig.server.gets[1].headers.containsKey('Range'), isFalse);
    expect(
      sha256.convert(await rig.apk.readAsBytes()).toString(),
      rig.server.sha,
    );
  });

  test('429：记一次失败、丢弃已下载的部分、不立即重试；又检查过且过了等待时间才再来', () async {
    rig.server.update = rig.server.offer(mandatory: true);
    await rig.boot();
    final u = rig.updater;
    expect(u.blocking, isTrue);
    await rig.part.create(recursive: true);
    await rig.part.writeAsBytes(rig.server.apk.sublist(0, 300000));
    await rig.side.writeAsString(rig.server.sha);
    rig.server
      ..statuses.add(429)
      ..errorHeaders = {'retry-after': '120'}
      ..errorBody = '{"error":"rate_limited","retry_after_s":300}';
    await rig.run();

    expect(u.phase, AipUpdatePhase.later);
    expect(u.blocking, isFalse, reason: '强制更新遇到 429 不挡用户');
    expect(await rig.part.exists(), isFalse);
    expect(await rig.side.exists(), isFalse);
    final failed = rig.server.last('failed');
    expect(failed['code'], 'UPDATE_HTTP_429');
    expect(failed['at_step'], 'download');
    expect(rig.server.gets, hasLength(1));

    // 用户马上再点：不发请求
    await rig.run();
    expect(rig.server.gets, hasLength(1));
    // 又检查了一次，但还没到平台要求的时间（取 Retry-After 和 retry_after_s 里较大的 300 秒）
    await rig.check(after: const Duration(seconds: 200));
    await rig.run();
    expect(rig.server.gets, hasLength(1));
    expect(u.phase, AipUpdatePhase.later);
    // 时间到了：回到前台时自动再试，从头下载
    rig.clock = rig.clock.add(const Duration(seconds: 120));
    await u.onResumed();
    await rig.settle();
    expect(rig.server.gets, hasLength(2));
    expect(rig.server.gets[1].headers.containsKey('Range'), isFalse);
    expect(rig.device.installs, hasLength(1));
    expect(u.blocking, isTrue);
  });

  test('续传时 404（版本被暂停）：丢弃已下载的部分；上报失败的答复不算“又检查了一次”', () async {
    await rig.boot();
    final u = rig.updater;
    await rig.part.create(recursive: true);
    await rig.part.writeAsBytes(rig.server.apk.sublist(0, 300000));
    await rig.side.writeAsString(rig.server.sha);
    rig.server.statuses.add(404);
    rig.server.errorBody = '<html>not found</html>';
    await rig.run();

    expect(rig.server.gets.single.headers['Range'], 'bytes=300000-');
    expect(rig.server.last('failed')['code'], 'UPDATE_HTTP_404');
    expect(u.phase, AipUpdatePhase.later);
    expect(await rig.part.exists(), isFalse);
    // 平台对那条失败上报的答复里还带着这个版本，但不能因此马上重试
    rig.clock = rig.clock.add(const Duration(minutes: 5));
    await u.onResumed();
    await rig.settle();
    expect(rig.server.gets, hasLength(1));
    // 下一次检查：平台不再给这个版本，候选清掉
    rig.server.update = null;
    await rig.check();
    expect(u.candidate, isNull);
    expect(u.phase, AipUpdatePhase.none);
  });

  test('sha256 对不上：删掉、不安装、下次检查再来', () async {
    await rig.boot();
    final bad = Uint8List.fromList(rig.server.apk);
    bad[1234] ^= 0xff;
    rig.server.serve = bad;
    await rig.run();

    expect(rig.device.installs, isEmpty);
    expect(await rig.apk.exists(), isFalse);
    expect(await rig.part.exists(), isFalse);
    expect(rig.server.last('failed')['code'], 'UPDATE_HASH');
    expect(rig.updater.phase, AipUpdatePhase.later);
  });

  test('服务器发来的比登记的大：按大小不符处理', () async {
    await rig.boot();
    rig.server.serve = Uint8List(_size + 10);
    await rig.run();
    expect(rig.device.installs, isEmpty);
    expect(rig.server.last('failed')['code'], 'UPDATE_SIZE');
    expect(await rig.part.exists(), isFalse);
  });

  test('存储空间不足：不发下载请求', () async {
    await rig.boot();
    rig.device.free = _size * 2;
    await rig.run();
    expect(rig.server.gets, isEmpty);
    expect(rig.server.last('failed')['code'], 'UPDATE_SPACE');
    expect(rig.updater.phase, AipUpdatePhase.error);
  });

  test('中途断线：自动接着下；一直断就报 UPDATE_NET，已下载的部分留着', () async {
    await rig.boot();
    rig.server.cutAfter.add(900000);
    await rig.run();
    expect(rig.server.gets, hasLength(2));
    expect(rig.server.gets[1].headers['Range'], 'bytes=900000-');
    expect(rig.device.installs, hasLength(1));

    // 另一台手机：下到一半后完全连不上
    final dead = _Rig(await tmp.createTemp('dead'));
    await dead.boot();
    final client = MockClient.streaming((req, body) async {
      if (req.method == 'POST') return dead.server.client().send(req);
      dead.server.gets.add(req);
      throw const SocketException('unreachable');
    });
    dead.updater = AipUpdater(
      telemetry: dead.telemetry,
      platform: dead.device,
      store: dead.uStore,
      client: client,
      now: () => dead.clock,
      retryDelays: const [Duration(milliseconds: 5), Duration(milliseconds: 5)],
    );
    await dead.updater.init();
    await dead.part.create(recursive: true);
    await dead.part.writeAsBytes(dead.server.apk.sublist(0, 400000));
    await dead.side.writeAsString(dead.server.sha);
    await dead.updater.start();
    await dead.settle();
    expect(dead.server.gets, hasLength(3), reason: '第一次 + 重试两次');
    expect(dead.updater.phase, AipUpdatePhase.error);
    expect(await dead.part.length(), 400000);
    expect(dead.device.installs, isEmpty);
  });

  test('跳到别的域名：拒绝，不跟过去', () async {
    await rig.boot();
    rig.server.redirectTo = 'https://cdn.example.com/AI-Pilot-arm64-v8a.apk';
    await rig.run();
    expect(rig.server.gets, hasLength(1));
    expect(rig.server.last('failed')['code'], 'UPDATE_HTTP_302');
    expect(rig.device.installs, isEmpty);
  });

  test('还没允许“安装未知应用”：先引导；没允许就回来报 UPDATE_NO_PERMISSION；允许后自动继续', () async {
    await rig.boot();
    final u = rig.updater;
    rig.device.allowed = false;
    await rig.run();
    expect(u.phase, AipUpdatePhase.needPermission);
    expect(rig.device.installs, isEmpty);
    expect(rig.server.steps.contains('install_prompt'), isFalse);

    await u.openInstallSettings();
    u.onPaused();
    await u.onResumed();
    await rig.settle();
    expect(rig.device.settingsOpened, 1);
    expect(rig.server.last('failed')['code'], 'UPDATE_NO_PERMISSION');
    expect(u.phase, AipUpdatePhase.needPermission);

    await u.openInstallSettings();
    rig.device.allowed = true;
    u.onPaused();
    await u.onResumed();
    await rig.settle();
    expect(rig.device.installs, [rig.apk.path]);
    expect(rig.server.last('install_prompt')['unknown_sources'], true);
    expect(rig.server.gets, hasLength(1), reason: '安装包已经下好，不重新下载');
  });

  test('安装器的结果：取消后可以再装；签名不一致就删包等下一次', () async {
    await rig.boot();
    final u = rig.updater;
    await rig.run();
    rig.device.onInstallResult!(-1, null); // 等用户确认：不算结果
    expect(u.phase, AipUpdatePhase.installing);
    rig.device.onInstallResult!(3, 'User rejected');
    await rig.settle();
    expect(rig.server.last('failed'), {
      'step': 'failed',
      'to_code': 2008,
      'code': 'UPDATE_CANCELLED',
      'at_step': 'install',
    });
    expect(u.phase, AipUpdatePhase.ready);
    expect(await rig.apk.exists(), isTrue);
    await rig.run();
    expect(rig.device.installs, hasLength(2));
    expect(rig.server.gets, hasLength(1));

    rig.device.onInstallResult!(5, 'signatures do not match');
    await rig.settle();
    expect(rig.server.last('failed')['code'], 'UPDATE_SIGNATURE');
    expect(await rig.apk.exists(), isFalse);
    expect(u.phase, AipUpdatePhase.later);
    // 没有在等的安装时，迟到的结果不理会
    rig.device.onInstallResult!(2, null);
    await rig.settle();
    expect(u.phase, AipUpdatePhase.later);
    expect(rig.server.steps.where((s) => s == 'failed'), hasLength(2));
  });

  test('下次启动：版本升上去了报 installed；24 小时还没升上去报 UPDATE_NOT_INSTALLED', () async {
    await rig.boot();
    await rig.run();
    expect(rig.device.installs, hasLength(1));

    // 没装上、过了不到一天：什么都不报
    rig.clock = rig.clock.add(const Duration(hours: 3));
    await rig.boot(check: false);
    await rig.settle();
    expect(rig.server.steps.contains('installed'), isFalse);
    expect(rig.server.steps.where((s) => s == 'failed'), isEmpty);
    expect(rig.updater.phase, AipUpdatePhase.ready, reason: '安装包还在，可以直接装');

    // 装上了
    rig.env.versionCode = 2008;
    rig.server.update = null;
    await rig.boot(check: false);
    await rig.settle();
    expect(rig.server.last('installed'), {
      'step': 'installed',
      'from_code': 2007,
      'to_code': 2008,
    });
    expect(await rig.apk.exists(), isFalse, reason: '装好后删掉安装包');
    // 再启动一次不重复报
    await rig.boot(check: false);
    await rig.settle();
    expect(rig.server.steps.where((s) => s == 'installed'), hasLength(1));
  });

  test('交给安装器 24 小时后版本没变：UPDATE_NOT_INSTALLED', () async {
    await rig.boot();
    await rig.run();
    rig.clock = rig.clock.add(const Duration(hours: 25));
    await rig.boot(check: false);
    await rig.settle();
    final failed = rig.server.last('failed');
    expect(failed['code'], 'UPDATE_NOT_INSTALLED');
    expect(failed['to_code'], 2008);
  });

  test('下载途中候选换了版本：停下，旧文件一并删除', () async {
    await rig.boot();
    final u = rig.updater;
    rig.server.gate = Completer<void>();
    final job = u.start();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(u.phase, AipUpdatePhase.downloading);
    expect(await rig.part.exists(), isTrue);

    rig.server.update = rig.server.offer(code: 2009)..['version'] = '0.1.8';
    await rig.check();
    await job;
    await rig.settle();
    expect(u.candidate?.versionCode, 2009);
    expect(u.phase, AipUpdatePhase.available);
    expect(await rig.part.exists(), isFalse);
    expect(await rig.side.exists(), isFalse);
    expect(rig.device.installs, isEmpty);
  });

  test('切到后台就暂停，回来接着下，不重复报 download_start', () async {
    await rig.boot();
    final u = rig.updater;
    rig.server.gate = Completer<void>();
    unawaited(u.start());
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(u.phase, AipUpdatePhase.downloading);
    u.onPaused();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final have = await rig.part.length();
    expect(have, greaterThan(0));
    expect(rig.device.installs, isEmpty);

    await u.onResumed();
    await rig.settle();
    expect(rig.server.gets, hasLength(2));
    expect(rig.server.gets[1].headers['Range'], 'bytes=$have-');
    expect(rig.device.installs, hasLength(1));
    expect(rig.server.steps.where((s) => s == 'download_start'), hasLength(1));
  });

  test('移动数据：先问用户，同意了才下载；没有网络时提示需要联网', () async {
    await rig.boot();
    final u = rig.updater;
    rig.env.net = 'cellular';
    await rig.run();
    expect(u.askCellular, isTrue);
    expect(rig.server.gets, isEmpty);
    u.declineCellular();
    expect(u.askCellular, isFalse);
    await rig.run(allowCellular: true);
    expect(rig.server.gets, hasLength(1));
    expect(rig.server.last('download_start')['conn'], 'cellular');

    final offline = _Rig(await tmp.createTemp('off'));
    await offline.boot();
    offline.env.net = 'none';
    await offline.run();
    expect(offline.server.gets, isEmpty);
    expect(offline.updater.phase, AipUpdatePhase.error);
    expect(offline.updater.notice, contains('联网'));
  });

  test('“以后再说”：同一个版本 3 天内不再主动提示', () async {
    await rig.boot();
    final u = rig.updater;
    expect(u.shouldPrompt, isTrue);
    await u.snooze();
    expect(u.shouldPrompt, isFalse);
    rig.clock = rig.clock.add(const Duration(days: 2));
    await rig.boot(check: false);
    expect(rig.updater.shouldPrompt, isFalse);
    rig.clock = rig.clock.add(const Duration(days: 2));
    await rig.boot(check: false);
    expect(rig.updater.shouldPrompt, isTrue);
    rig.updater.markPrompted();
    expect(rig.updater.shouldPrompt, isFalse);
  });

  test('各品牌的“安装未知应用”说明', () {
    expect(aipInstallHint('xiaomi redmi').path, contains('隐私保护'));
    expect(aipInstallHint('huawei honor').extra, contains('纯净模式'));
    expect(aipInstallHint('oppo oneplus').path, contains('权限与隐私'));
    expect(aipInstallHint('vivo iqoo').path, contains('更多安全设置'));
    expect(aipInstallHint('samsung samsung').extra, contains('Auto Blocker'));
    expect(aipInstallHint('google google').extra, isNull);
  });

  group('界面', () {
    Future<_Rig> ready(WidgetTester tester, {required bool mandatory}) async {
      final r = _Rig(tmp);
      r.server.update = r.server.offer(mandatory: mandatory);
      await tester.runAsync(() async {
        await r.boot();
        // 界面测试里不发更新结果上报：那些请求是在测试的假时钟里发起的，
        // 和 runAsync 里的真实等待混在一起会互相卡住。上报的内容在上面的用例里核对过了。
        await r.telemetry.setUserEnabled(false);
      });
      return r;
    }

    Widget app(GlobalKey<NavigatorState> nav) => MaterialApp(
      navigatorKey: nav,
      builder: (context, child) =>
          AipUpdateGate(navigatorKey: nav, child: child!),
      home: const Scaffold(body: Center(child: Text('聊天界面'))),
    );

    tearDown(() => AipUpdater.holder.value = null);

    testWidgets('强制更新整屏挡住；平台暂时不让下载时不挡', (tester) async {
      final r = await ready(tester, mandatory: true);
      AipUpdater.holder.value = r.updater;
      await tester.pumpWidget(app(GlobalKey<NavigatorState>()));
      await tester.pump();
      expect(find.text('需要更新到 0.1.7'), findsOneWidget);
      expect(find.text('下载并安装'), findsOneWidget);
      expect(find.text('以后再说'), findsNothing);
      expect(find.textContaining('不允许应用自己悄悄安装'), findsOneWidget);
      expect(tester.takeException(), isNull);

      r.server.statuses.add(429);
      await tester.runAsync(() => r.run());
      await tester.pump();
      expect(r.updater.phase, AipUpdatePhase.later);
      expect(find.text('需要更新到 0.1.7'), findsNothing);
      expect(find.text('聊天界面'), findsOneWidget);
    });

    testWidgets('普通更新弹一次提示；点“以后再说”后收起并记下', (tester) async {
      final r = await ready(tester, mandatory: false);
      AipUpdater.holder.value = r.updater;
      await tester.pumpWidget(app(GlobalKey<NavigatorState>()));
      await tester.pumpAndSettle();
      expect(find.text('有新版本 0.1.7'), findsOneWidget);
      expect(find.text('改进了应用更新。'), findsOneWidget);
      await tester.tap(find.text('以后再说'));
      await tester.pumpAndSettle();
      expect(find.text('有新版本 0.1.7'), findsNothing);
      expect(r.updater.snoozed, isTrue);
      expect(r.updater.shouldPrompt, isFalse);
    });

    testWidgets('需要允许安装未知应用时显示说明和“去设置”', (tester) async {
      final r = await ready(tester, mandatory: true);
      r.device.allowed = false;
      await tester.runAsync(() => r.run());
      AipUpdater.holder.value = r.updater;
      aipUpdateBrand = 'xiaomi redmi';
      await tester.pumpWidget(app(GlobalKey<NavigatorState>()));
      await tester.pump();
      expect(find.textContaining('安装未知应用'), findsWidgets);
      expect(find.textContaining('隐私保护'), findsOneWidget);
      await tester.tap(find.text('去设置'));
      await tester.pump();
      expect(r.device.settingsOpened, 1);
      aipUpdateBrand = '';
    });

    // 设置页 / 关于页的“检查更新”入口：同一个函数 aipCheckForUpdate。
    Widget appWithCheck(GlobalKey<NavigatorState> nav) => MaterialApp(
      navigatorKey: nav,
      builder: (context, child) =>
          AppSnackBarOverlay(child: AipUpdateGate(navigatorKey: nav, child: child!)),
      home: Scaffold(
        body: Builder(
          builder: (ctx) => Column(
            children: [
              const Text('聊天界面'),
              const AipUpdateBadge(),
              TextButton(
                onPressed: () => aipCheckForUpdate(ctx),
                child: const Text('点我检查'),
              ),
            ],
          ),
        ),
      ),
    );

    List<String> toasts() => AppSnackBarManager()
        .activeToasts
        .map((e) => e.notification.message)
        .toList();

    /// 提示框里的标题（首页上的 AipUpdateBadge 也写着“有新版本 x”，所以限定在 Dialog 里找）。
    Finder dialogTitle() => find.descendant(
      of: find.byType(Dialog),
      matching: find.text('有新版本 0.1.7'),
    );

    /// 提示条走完收起动画；它们是在 runAsync 里弹出的，计时器在真实时钟里，这里手动收起。
    Future<void> drainToasts(WidgetTester tester) async {
      AppSnackBarManager().dismissAll();
      await tester.pump(); // 收起动画的 ticker 起步
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 50));
    }

    testWidgets('手动检查：检查中显示“正在检查…”，有新版本只弹一次提示框', (tester) async {
      final r = _Rig(tmp);
      r.server.update = r.server.offer();
      await tester.runAsync(() async {
        await r.boot(check: false);
        await r.telemetry.setUserEnabled(false);
      });
      AipUpdater.holder.value = r.updater;
      await tester.pumpWidget(appWithCheck(GlobalKey<NavigatorState>()));
      await tester.pump();
      expect(find.text('正在检查…'), findsNothing);

      final hold = Completer<void>();
      r.server.postGate = hold;
      // 手动检查的请求链在 runAsync 的真实时钟里跑
      await tester.runAsync(() async {
        await tester.tap(find.text('点我检查'));
        final until = DateTime.now().add(const Duration(seconds: 2));
        while (r.server.pings.isEmpty && DateTime.now().isBefore(until)) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      });
      await tester.pump();
      // 请求真的发出去了，等平台答复；这时显示“正在检查…”
      expect(
        r.server.pings.where((p) => p['event'] == 'check'),
        hasLength(1),
      );
      expect(find.text('正在检查…'), findsOneWidget);
      // 检查中再点不会重复发
      await tester.runAsync(() async {
        await tester.tap(find.text('点我检查'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
      expect(
        r.server.pings.where((p) => p['event'] == 'check'),
        hasLength(1),
      );

      hold.complete();
      await tester.pump();
      await tester.runAsync(() => r.settle());
      await tester.pumpAndSettle();
      expect(find.text('正在检查…'), findsNothing);
      // 只弹一个提示框（自动提示和手动检查不叠两个）
      expect(dialogTitle(), findsOneWidget);
      expect(toasts(), isEmpty);
      expect(tester.takeException(), isNull);
      // 关掉提示框（手动检查的入口在提示框关掉后才结束）
      await tester.tap(find.text('以后再说'));
      await tester.pumpAndSettle();
      expect(dialogTitle(), findsNothing);
      await drainToasts(tester);
    });

    testWidgets('手动检查不受“以后再说”和“本次已提示”限制，有新版本照样打开提示框', (tester) async {
      final r = _Rig(tmp);
      r.server.update = r.server.offer();
      await tester.runAsync(() async {
        await r.boot();
        await r.telemetry.setUserEnabled(false);
      });
      AipUpdater.holder.value = r.updater;
      await tester.pumpWidget(appWithCheck(GlobalKey<NavigatorState>()));
      await tester.pumpAndSettle();
      // 启动后自动弹过一次
      expect(dialogTitle(), findsOneWidget);
      await tester.tap(find.text('以后再说'));
      await tester.pumpAndSettle();
      expect(r.updater.snoozed, isTrue);
      expect(r.updater.shouldPrompt, isFalse);
      r.updater.markPrompted();

      r.clock = r.clock.add(const Duration(seconds: 11));
      await tester.runAsync(() async {
        await tester.tap(find.text('点我检查'));
      });
      await tester.runAsync(() => r.settle());
      await tester.pumpAndSettle();
      // 手动点：仍然打开提示框，而且只开一个
      expect(dialogTitle(), findsOneWidget);
      // 启动时查过一次，这次又真的发了一次请求
      expect(
        r.server.pings.where((p) => p['event'] == 'check'),
        hasLength(2),
      );
      await tester.tap(find.text('以后再说'));
      await tester.pumpAndSettle();
      expect(dialogTitle(), findsNothing);
      await drainToasts(tester);
    });

    testWidgets('手动检查：没有新版本时提示“已是最新版本”，不弹提示框', (tester) async {
      final r = _Rig(tmp);
      r.server.update = null;
      await tester.runAsync(() async {
        await r.boot(check: false);
        await r.telemetry.setUserEnabled(false);
      });
      AipUpdater.holder.value = r.updater;
      await tester.pumpWidget(appWithCheck(GlobalKey<NavigatorState>()));
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.text('点我检查'));
      });
      await tester.runAsync(() => r.settle());
      await tester.pumpAndSettle();
      expect(toasts(), ['已是最新版本。']);
      expect(find.textContaining('有新版本'), findsNothing);
      await drainToasts(tester);
    });

    testWidgets('手动检查失败：说明原因，不拿旧候选冒充结果', (tester) async {
      final r = _Rig(tmp);
      r.server.update = r.server.offer();
      await tester.runAsync(() async {
        await r.boot();
        await r.telemetry.setUserEnabled(false);
      });
      AipUpdater.holder.value = r.updater;
      await tester.pumpWidget(appWithCheck(GlobalKey<NavigatorState>()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('以后再说'));
      await tester.pumpAndSettle();
      r.updater.markPrompted();

      r.server.postStatus = 500;
      r.clock = r.clock.add(const Duration(seconds: 11));
      await tester.runAsync(() async {
        await tester.tap(find.text('点我检查'));
      });
      await tester.runAsync(() => r.settle());
      await tester.pumpAndSettle();
      expect(dialogTitle(), findsNothing);
      expect(toasts(), hasLength(1));
      expect(toasts().single, contains('暂时无法检查更新'));
      expect(toasts().single, contains('服务器'));
      await drainToasts(tester);
    });
  });
}
