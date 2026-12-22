// 手机端上报的测试：平台是内存里的假平台，不发任何真实请求。
import 'dart:convert';

import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/aip_telemetry.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'fake_gateway.dart';

class _Env extends AipTelemetryEnv {
  _Env(this._session);
  final AipSession? _session;
  String net = 'wifi';
  AipModelRef? model = (provider: 'Claude', id: 'claude-opus-5-5');
  Map<String, dynamic> device = {
    'os': 'android',
    'os_version': '13',
    'sdk': 33,
    'brand': 'google',
    'manufacturer': 'Google',
    'model': 'Pixel 4 XL',
    'abis': ['arm64-v8a', 'armeabi-v7a', 'armeabi'],
    'locale': 'zh-CN',
    'tz': 'Asia/Shanghai',
  };

  @override
  Future<Map<String, dynamic>> appInfo() async => {
    'version': '0.1.3',
    'version_code': 2004,
    'package': 'cc.claudegpt.aipilot',
    'abi': 'arm64-v8a',
    'installer': null,
    'first_install_at': '2026-11-25T07:59:40.000Z',
  };

  @override
  Future<Map<String, dynamic>> deviceInfo() async => device;

  @override
  Future<String> netType() async => net;

  @override
  AipModelRef? currentModel() => model;

  @override
  AipSession? get session => _session;
}

/// 假平台：记下收到的请求，按设定的状态码回应。
class _Platform {
  final List<Map<String, dynamic>> bodies = [];
  final List<http.Request> requests = [];
  int status = 200;
  bool offline = false;
  Map<String, dynamic> reply = {
    'ok': true,
    'next_ping_s': 86400,
    'enabled': true,
    'update': null,
  };
  Map<String, String> headers = {};

  http.Client client() => MockClient((req) async {
    if (offline) throw http.ClientException('offline', req.url);
    requests.add(req);
    bodies.add(jsonDecode(req.body) as Map<String, dynamic>);
    return http.Response(
      status == 200 ? jsonEncode(reply) : '{"error":"x"}',
      status,
      headers: {'content-type': 'application/json', ...headers},
    );
  });

  List<String> get events => [for (final b in bodies) '${b['event']}'];
}

void main() {
  late FakeGateway gw;
  late _Platform platform;
  late MemoryAipTelemetryStore store;
  late DateTime now;
  late _Env env;

  const claudeKey = 'sk-claude-0123456789abcdefWXYZ';

  Future<AipSession> accountSession() async {
    final s = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
      deviceModel: () async => 'Pixel 4 XL',
    );
    await s.login(gw.email, gw.password);
    return s;
  }

  Future<AipSession> keySession() async {
    gw.keyModels[claudeKey] = ['claude-opus-5-5'];
    final s = AipSession(
      store: MemoryAipSecureStore(),
      api: GatewayApi(client: gw.client()),
    );
    await s.loginWithKeys([claudeKey]);
    return s;
  }

  Future<AipTelemetry> start({AipSession? session}) async {
    env = _Env(session);
    final t = AipTelemetry(
      env: env,
      store: store,
      client: platform.client(),
      now: () => now,
    );
    await t.init();
    return t;
  }

  void advance(Duration d) => now = now.add(d);

  setUp(() {
    gw = FakeGateway();
    platform = _Platform();
    store = MemoryAipTelemetryStore();
    now = DateTime.utc(2026, 11, 25, 8, 0, 2, 417);
  });

  group('启动上报', () {
    test('没登录：字段齐全，发往 /aip-report/mobile/ping，带平台标识头', () async {
      final t = await start();
      await t.reportStart();

      final req = platform.requests.single;
      expect(
        req.url.toString(),
        'https://claude-gpt.cc/aip-report/mobile/ping',
      );
      expect(req.headers['X-AIP-Platform'], 'android');
      expect(req.headers['X-AIP-Version'], '0.1.3');
      expect(req.headers['X-AIP-Brand'], 'claude-gpt');
      expect(req.headers.containsKey('Authorization'), isFalse);

      final b = platform.bodies.single;
      expect(b['v'], 1);
      expect(b['event'], 'start');
      expect(b['at'], '2026-11-25T08:00:02.417Z');
      expect(
        b['install_id'],
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
      expect(b['app']['package'], 'cc.claudegpt.aipilot');
      expect(b['app']['version_code'], 2004);
      expect(b['device']['model'], 'Pixel 4 XL');
      expect(b['account'], {'login': 'none', 'user_id': null});
      expect(b['keys'], {'claude': null, 'gpt': null, 'grok': null});
      expect(b['net'], {'type': 'wifi'});
      expect(b['errors']['total'], 0);
      expect(b['extra'], {'trigger': 'cold', 'prev_exit': 'unknown'});
    });

    test('安装 ID 生成一次后不变', () async {
      final a = await start();
      final id = a.installId;
      final b = await start();
      expect(b.installId, id);
    });

    test('平台账号登录：报账号编号、专用密钥的编号和尾号；没有完整密钥、邮箱、用户名', () async {
      final session = await accountSession();
      final t = await start(session: session);
      await t.reportStart();

      final b = platform.bodies.single;
      expect(b['account'], {'login': 'account', 'user_id': 42});
      final claude = b['keys']['claude'] as Map;
      expect(claude.keys.toSet(), {'id', 'tail'});
      expect(claude['id'], session.data!.keyIds[AipApp.claude]);
      expect(
        claude['tail'],
        session
            .keyFor(AipApp.claude)
            .substring(session.keyFor(AipApp.claude).length - 4),
      );
      final raw = platform.requests.single.body;
      expect(raw.contains(session.keyFor(AipApp.claude)), isFalse);
      expect(raw.contains(session.keyFor(AipApp.gpt)), isFalse);
      expect(raw.contains(gw.email), isFalse);
      expect(raw.contains('tester'), isFalse);
      expect(raw.contains(gw.password), isFalse);
      expect(raw.contains('access-'), isFalse);
      expect(raw.contains('refresh-'), isFalse);
    });

    test('API 密钥登录：启动上报带完整密钥，不带 id', () async {
      final t = await start(session: await keySession());
      await t.reportStart();

      final b = platform.bodies.single;
      expect(b['account'], {'login': 'key', 'user_id': null});
      expect(b['keys']['claude'], {'tail': 'WXYZ', 'key': claudeKey});
      expect(b['keys']['gpt'], isNull);
    });

    test('上次没有正常退出：prev_exit 为 crash，并记一条 CRASH', () async {
      await (await start()).reportStart(); // 运行中，没有 onPaused
      platform.bodies.clear();
      advance(const Duration(minutes: 5));
      final t = await start();
      expect(t.prevExit, 'crash');
      await t.reportStart();
      final b = platform.bodies.single;
      expect(b['extra']['prev_exit'], 'crash');
      expect(b['errors']['by_code'], {'CRASH': 1});
    });

    test('上次正常切到后台：prev_exit 为 ok', () async {
      final a = await start();
      await a.onPaused();
      final b = await start();
      expect(b.prevExit, 'ok');
    });

    test('品牌、厂商、机型各截到 60 字符；模型名形如密钥的不报', () async {
      final t = await start();
      env.model = (provider: 'Claude', id: 'sk-abcdefghijklmnopqrstuvwxyz0123');
      // device 在 init 时已经取过并截断，这里重新起一个带长字段的
      final long = 'x' * 100;
      final env2 = _Env(null)
        ..device = {
          ...env.device,
          'brand': long,
          'manufacturer': long,
          'model': long,
        }
        ..model = (provider: 'Claude', id: 'sk-abcdefghijklmnopqrstuvwxyz0123');
      final t2 = AipTelemetry(
        env: env2,
        store: MemoryAipTelemetryStore(),
        client: platform.client(),
        now: () => now,
      );
      await t2.init();
      await t2.reportStart();
      final b = platform.bodies.single;
      expect((b['device']['brand'] as String).length, 60);
      expect((b['device']['manufacturer'] as String).length, 60);
      expect((b['device']['model'] as String).length, 60);
      expect(b['model'], isNull);
      expect(t.installId, isNotEmpty);
    });

    test('自动上报至少间隔 60 秒', () async {
      final t = await start();
      await t.reportStart();
      await t.reportStart();
      expect(platform.bodies, hasLength(1));
    });
  });

  group('心跳', () {
    test('回到前台：没到 24 小时不发，过了才发', () async {
      final t = await start();
      await t.reportStart();
      advance(const Duration(hours: 23));
      await t.onResumed();
      expect(platform.events, ['start']);
      advance(const Duration(hours: 2));
      await t.onResumed();
      expect(platform.events, ['start', 'heartbeat']);
      expect(platform.bodies.last['extra'], {'trigger': 'resume'});
    });

    test('平台可以调整心跳间隔（钳制在 1 小时到 7 天）', () async {
      platform.reply = {
        'ok': true,
        'next_ping_s': 60,
        'enabled': true,
        'update': null,
      };
      final t = await start();
      await t.reportStart();
      advance(const Duration(minutes: 59));
      await t.onResumed();
      expect(platform.events, ['start']);
      advance(const Duration(minutes: 2));
      await t.onResumed();
      expect(platform.events, ['start', 'heartbeat']);
    });
  });

  group('登录和退出', () {
    test('账号登录：login 事件带方式和新建密钥数，不带完整密钥', () async {
      final session = await accountSession();
      final t = await start(session: session);
      await t.reportLogin(keyMode: false, newKeys: session.lastNewKeys);

      expect(platform.events, ['login']);
      final b = platform.bodies.single;
      expect(b['extra'], {'mode': 'account', 'new_keys': 2});
      expect(b['account']['user_id'], 42);
      expect(platform.requests.single.body.contains('"key"'), isFalse);
    });

    test('API 密钥登录：login 之后立刻补一次带完整密钥的心跳', () async {
      final t = await start(session: await keySession());
      await t.reportStart();
      advance(const Duration(seconds: 5));
      await t.reportLogin(keyMode: true);

      expect(platform.events, ['start', 'login', 'heartbeat']);
      final login = platform.bodies[1];
      expect(login['keys']['claude'], {'tail': 'WXYZ'});
      final hb = platform.bodies[2];
      expect(hb['extra'], {'trigger': 'login'});
      expect(hb['keys']['claude'], {'tail': 'WXYZ', 'key': claudeKey});
    });

    test('退出：内容是退出前的账号和密钥编号', () async {
      final session = await accountSession();
      final t = await start(session: session);
      final keyId = session.data!.keyIds[AipApp.claude];
      await t.reportLogout();
      await session.logout();

      final b = platform.bodies.single;
      expect(b['event'], 'logout');
      expect(b['account'], {'login': 'account', 'user_id': 42});
      expect(b['keys']['claude']['id'], keyId);
    });

    test('断网时退出：进待发队列，下次启动补发，at 一字不变，标 queued', () async {
      final session = await accountSession();
      final t = await start(session: session);
      platform.offline = true;
      await t.reportLogout();
      await session.logout();
      expect(platform.bodies, isEmpty);
      // 待发队列里没有完整密钥和令牌
      expect(
        store.content!.contains(
          session.keyFor(AipApp.claude).isEmpty ? 'sk-test' : 'sk-',
        ),
        isFalse,
      );
      expect(store.content!.contains('refresh-'), isFalse);

      platform.offline = false;
      advance(const Duration(hours: 1));
      final next = await start();
      expect(next.prevExit, 'ok'); // 退出登录后的重启不算闪退
      await next.reportStart();

      expect(platform.events, ['logout', 'start']);
      final logout = platform.bodies.first;
      expect(logout['at'], '2026-11-25T08:00:02.417Z');
      expect(logout['extra'], {'queued': true});
      expect(logout['account']['user_id'], 42);
      // 补发成功后队列清空
      platform.bodies.clear();
      advance(const Duration(minutes: 2));
      await next.reportStart();
      expect(platform.events, ['start']);
    });
  });

  group('错误计数', () {
    test('只记代码，随下一次上报带上；收到 200 才清零并换新的 since', () async {
      final t = await start();
      t.recordError('NET', 'chat', model: 'claude-opus-5-5');
      t.recordError('HTTP_502', 'chat', http: 502);
      await t.idle();
      advance(const Duration(minutes: 2));
      await t.reportStart();

      final e = platform.bodies.single['errors'] as Map;
      expect(e['since'], '2026-11-25T08:00:02.417Z');
      expect(e['total'], 2);
      expect(e['by_code'], {'NET': 1, 'HTTP_502': 1});
      expect(e['recent'], hasLength(2));
      expect(e['recent'][0], {
        'at': '2026-11-25T08:00:02.417Z',
        'code': 'NET',
        'where': 'chat',
        'model': 'claude-opus-5-5',
      });
      expect(e['recent'][1]['http'], 502);

      advance(const Duration(hours: 25));
      await t.onResumed();
      final e2 = platform.bodies.last['errors'] as Map;
      expect(e2['total'], 0);
      expect(e2['since'], isNot(e['since']));
    });

    test('没收到 200：不清零，since 不变，下一次带着累加后的计数', () async {
      final t = await start();
      t.recordError('NET', 'chat');
      await t.idle();
      platform.status = 502;
      advance(const Duration(minutes: 2));
      await t.reportStart();
      expect(platform.bodies.single['errors']['total'], 1);

      t.recordError('NET', 'models');
      await t.idle();
      platform.status = 200;
      advance(const Duration(minutes: 6)); // 过了第一次失败后的 5 分钟
      await t.onResumed();
      final e = platform.bodies.last['errors'] as Map;
      expect(e['since'], '2026-11-25T08:00:02.417Z');
      expect(e['total'], 2);
    });

    test('要紧的错误（登录失效）马上触发一次 error 上报', () async {
      final t = await start();
      t.recordError('NO_SESSION', 'login', http: 401);
      await t.idle();
      expect(platform.events, ['error']);
      expect(platform.bodies.single['errors']['by_code'], {'NO_SESSION': 1});
    });

    test('0.2.9：没数据超时（TIMEOUT）和空回复（EMPTY）第一次就马上上报', () async {
      final t = await start();
      t.recordError('TIMEOUT', 'chat');
      await t.idle();
      expect(platform.events, ['error']);
      expect(platform.bodies.single['errors']['by_code'], {'TIMEOUT': 1});

      // 自动上报之间有 60 秒间隔；等过间隔，EMPTY 同样第一次就马上报
      advance(const Duration(minutes: 2));
      t.recordError('EMPTY', 'chat');
      await t.idle();
      expect(platform.events, ['error', 'error']);
      expect(platform.bodies.last['errors']['by_code'], {'EMPTY': 1});
    });

    test('普通错误 10 分钟内出现 3 次才触发，同一种 10 分钟内只触发一次', () async {
      final t = await start();
      t.recordError('HTTP_502', 'chat', http: 502);
      t.recordError('HTTP_502', 'chat', http: 502);
      await t.idle();
      expect(platform.events, isEmpty);
      t.recordError('HTTP_502', 'chat', http: 502);
      await t.idle();
      expect(platform.events, ['error']);
      advance(const Duration(minutes: 2));
      t.recordError('HTTP_502', 'chat', http: 502);
      t.recordError('HTTP_502', 'chat', http: 502);
      t.recordError('HTTP_502', 'chat', http: 502);
      await t.idle();
      expect(platform.events, ['error']);
    });

    test('错误代码只保留字母数字下划线，最近明细最多 10 条', () async {
      final t = await start();
      for (var i = 0; i < 15; i++) {
        t.recordError('http 5xx: 用户输入的内容', 'chat');
      }
      await t.idle();
      // 同一种错误出现 3 次触发了一次 error 上报，15 条都在里面
      expect(platform.events, ['error']);
      final e = platform.bodies.single['errors'] as Map;
      expect(e['total'], 15);
      expect(
        (e['by_code'] as Map).keys.single,
        matches(RegExp(r'^[A-Z0-9_]{1,30}$')),
      );
      expect(e['recent'], hasLength(10));
      expect(platform.requests.single.body.contains('用户输入'), isFalse);
    });
  });

  group('失败处理', () {
    test('5xx：5 分钟、10 分钟、30 分钟退避', () async {
      final t = await start();
      platform.status = 503;
      await t.reportStart();
      expect(platform.bodies, hasLength(1));
      advance(const Duration(minutes: 4));
      await t.onResumed(); // 从没成功过，本来该发，但在退避期内
      expect(platform.bodies, hasLength(1));
      advance(const Duration(minutes: 2));
      await t.onResumed();
      expect(platform.bodies, hasLength(2));
      advance(const Duration(minutes: 9));
      await t.onResumed();
      expect(platform.bodies, hasLength(2));
      advance(const Duration(minutes: 2));
      await t.onResumed();
      expect(platform.bodies, hasLength(3));
    });

    test('404：当作平台没有这个接口，6 小时内不再发，队列清空', () async {
      final t = await start(session: await accountSession());
      platform.status = 404;
      await t.reportLogin(keyMode: false);
      expect(platform.bodies, hasLength(1));
      advance(const Duration(hours: 5));
      await t.onResumed();
      await t.reportLogin(keyMode: false);
      expect(platform.bodies, hasLength(1));
      platform.status = 200;
      advance(const Duration(hours: 2));
      await t.onResumed();
      expect(platform.events, ['login', 'heartbeat']);
    });

    test('400：丢掉这一条，不重试，不影响后面的上报', () async {
      final t = await start(session: await accountSession());
      platform.status = 400;
      await t.reportLogin(keyMode: false);
      expect(t.lastDropped, contains('login'));
      expect(t.lastDropped, contains('HTTP 400'));
      platform.status = 200;
      advance(const Duration(minutes: 2));
      await t.reportStart();
      expect(platform.events, ['login', 'start']); // login 没有被重发
    });

    test('429：按 Retry-After 等', () async {
      final t = await start();
      platform.status = 429;
      platform.headers = {'retry-after': '1800'};
      await t.reportStart();
      platform.status = 200;
      advance(const Duration(minutes: 20));
      await t.onResumed();
      expect(platform.bodies, hasLength(1));
      advance(const Duration(minutes: 11));
      await t.onResumed();
      expect(platform.bodies, hasLength(2));
    });

    test('413：下一次不带错误明细', () async {
      final t = await start();
      t.recordError('NET', 'chat');
      await t.idle();
      platform.status = 413;
      advance(const Duration(minutes: 2));
      await t.reportStart();
      platform.status = 200;
      advance(const Duration(minutes: 6));
      await t.onResumed();
      final e = platform.bodies.last['errors'] as Map;
      expect(e['total'], 1);
      expect(e['recent'], isEmpty);
    });

    test('平台回 enabled:false：安静 7 天，检查更新照常', () async {
      final t = await start();
      platform.reply = {
        'ok': true,
        'next_ping_s': 3600,
        'enabled': false,
        'update': null,
      };
      await t.reportStart();
      advance(const Duration(days: 2));
      await t.onResumed();
      t.recordError('NO_SESSION', 'login');
      await t.idle();
      expect(platform.events, ['start']);
      expect(await t.check(), isTrue);
      expect(platform.events, ['start', 'check']);
      // 关着的时候检查更新只带最少的内容
      expect(platform.bodies.last.containsKey('account'), isFalse);
    });

    test('断网：不报错，下次照常', () async {
      final t = await start();
      platform.offline = true;
      await t.reportStart();
      expect(await t.check(), isFalse);
      platform.offline = false;
      advance(const Duration(minutes: 11)); // 连续失败两次，退避 10 分钟
      await t.onResumed();
      expect(platform.events, ['heartbeat']);
    });

    test('手动检查：10 秒内再点不重复发请求，也不会把上一次的失败说成“已是最新”', () async {
      final t = await start();
      platform.offline = true;
      expect(await t.check(), isFalse);
      expect(t.lastCheckError, isNotNull);
      // 10 秒窗口内再点：不发请求，返回上一次的真实结果（失败）
      expect(await t.check(), isFalse);
      expect(platform.bodies, isEmpty);
      expect(t.lastCheckError, isNotNull);
      // 过了 10 秒再点：真的发请求；成功后清掉失败原因
      platform.offline = false;
      advance(const Duration(seconds: 11));
      expect(await t.check(), isTrue);
      expect(platform.events, ['check']);
      expect(t.lastCheckError, isNull);
      // 成功后窗口内再点：不发请求，返回成功
      expect(await t.check(), isTrue);
      expect(platform.events, ['check']);
    });

    test('手动检查失败的原因：没网 / 服务器出错 / 平台不支持', () async {
      final t = await start();
      env.net = 'none';
      platform.offline = true;
      expect(await t.check(), isFalse);
      expect(t.lastCheckError, '没有网络连接');
      env.net = 'wifi';
      platform.offline = false;
      advance(const Duration(seconds: 11));
      platform.status = 503;
      expect(await t.check(), isFalse);
      expect(t.lastCheckError, contains('服务器'));
      advance(const Duration(seconds: 11));
      platform.status = 404;
      expect(await t.check(), isFalse);
      expect(t.lastCheckError, contains('不支持'));
      advance(const Duration(seconds: 11));
      platform.status = 200;
      expect(await t.check(), isTrue);
      expect(t.lastCheckError, isNull);
    });

    test('手动检查不受自动上报退避影响', () async {
      final t = await start();
      platform.status = 500;
      await t.reportStart(); // 失败一次，自动上报要退避 5 分钟
      platform.status = 200;
      expect(await t.check(), isTrue);
      expect(platform.events, ['start', 'check']);
    });

    test('重启后 10 秒内点检查更新：不发请求，也不冒充“已是最新”', () async {
      final t = await start();
      platform.offline = true;
      expect(await t.check(), isFalse);
      // 10 秒内重启（存储里的 last_check_ms 还在）
      advance(const Duration(seconds: 3));
      platform.offline = false;
      final again = await start();
      expect(await again.check(), isFalse);
      expect(platform.bodies, isEmpty);
      advance(const Duration(seconds: 8));
      expect(await again.check(), isTrue);
      expect(platform.events, ['check']);
    });
  });

  group('“发送使用情况”开关', () {
    test('关掉后不发启动、心跳、登录、退出、出错；只做精简的更新检查', () async {
      final session = await keySession();
      final t = await start(session: session);
      await t.setUserEnabled(false);
      await t.reportStart();
      await t.reportLogin(keyMode: true);
      t.recordError('NO_SESSION', 'login');
      await t.idle();
      await t.reportLogout();

      expect(platform.events, ['check']);
      final b = platform.bodies.single;
      expect(b.keys.toSet(), {
        'v',
        'event',
        'at',
        'install_id',
        'app',
        'device',
      });
      expect(b['app']['package'], 'cc.claudegpt.aipilot');
      expect(b['device'], {
        'sdk': 33,
        'abis': ['arm64-v8a', 'armeabi-v7a', 'armeabi'],
      });
      expect(platform.requests.single.body.contains(claudeKey), isFalse);
      expect(platform.requests.single.body.contains('WXYZ'), isFalse);
    });

    test('开关状态保存下来', () async {
      final t = await start();
      await t.setUserEnabled(false);
      final again = await start();
      expect(again.userEnabled, isFalse);
    });

    test('默认是开的', () async {
      expect((await start()).userEnabled, isTrue);
    });
  });

  group('候选更新（只解析，不下载）', () {
    Map<String, dynamic> update({
      int code = 2005,
      String abi = 'arm64-v8a',
      String? url,
      int size = 37473292,
    }) => {
      'version': '0.1.4',
      'version_code': code,
      'abi': abi,
      'size': size,
      'sha256': '0' * 64,
      'notes': '修复若干问题。',
      'mandatory': false,
      'min_sdk': 24,
      'url': url ?? '/aip-report/mobile/pkg/$code/AI-Pilot-$abi.apk',
    };

    test('合规的候选保存下来，重启后还在；平台回 null 时清掉', () async {
      final t = await start();
      platform.reply = {
        'ok': true,
        'next_ping_s': 86400,
        'enabled': true,
        'update': update(),
      };
      await t.reportStart();
      expect(t.candidate!.version, '0.1.4');
      expect(t.candidate!.versionCode, 2005);
      expect(
        t.candidate!.url,
        '/aip-report/mobile/pkg/2005/AI-Pilot-arm64-v8a.apk',
      );

      final again = await start();
      expect(again.candidate!.versionCode, 2005);

      platform.reply = {
        'ok': true,
        'next_ping_s': 86400,
        'enabled': true,
        'update': null,
      };
      expect(await again.check(), isTrue);
      expect(again.candidate, isNull);
    });

    test('不合规的一律当作没有', () async {
      final bad = <Map<String, dynamic>>[
        update(code: 2004), // 不比当前版本新
        update(code: 2003),
        update(url: 'https://evil.example/AI-Pilot-arm64-v8a.apk'),
        update(
          url: '/aip-report/mobile/pkg/2006/AI-Pilot-arm64-v8a.apk',
        ), // 路径里的版本对不上
        update(
          url: '/aip-report/mobile/pkg/2005/AI-Pilot-universal.apk',
        ), // 架构对不上
        update(size: 100),
        update()..['sha256'] = 'xyz',
        update()..['mandatory'] = 'yes',
        update()..['min_sdk'] = 99,
        update(abi: 'x86'),
      ];
      for (final u in bad) {
        expect(
          AipUpdateInfo.tryParse(u, currentVersionCode: 2004, deviceSdk: 33),
          isNull,
          reason: jsonEncode(u),
        );
      }
      expect(
        AipUpdateInfo.tryParse(
          update(),
          currentVersionCode: 2004,
          deviceSdk: 33,
        ),
        isNotNull,
      );
    });
  });

  test('时间一律带毫秒', () {
    expect(
      AipTelemetry.iso(DateTime.utc(2026, 11, 25, 8, 0, 2)),
      '2026-11-25T08:00:02.000Z',
    );
    expect(
      AipTelemetry.iso(DateTime.utc(2026, 11, 25, 8, 0, 2, 417, 999)),
      '2026-11-25T08:00:02.417Z',
    );
  });

  test('正文不超过 16384 字节', () async {
    final t = await start(session: await accountSession());
    for (var i = 0; i < 30; i++) {
      t.recordError('CODE_$i', 'chat', model: 'm' * 80);
    }
    await t.idle();
    advance(const Duration(minutes: 11));
    await t.reportStart();
    for (final r in platform.requests) {
      expect(
        utf8.encode(r.body).length,
        lessThanOrEqualTo(AipTelemetry.maxBodyBytes),
      );
    }
  });
}
