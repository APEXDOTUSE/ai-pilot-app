// 仅自检包使用（--dart-define=AIP_SELFTEST=true 才生效，正式包里这些代码不执行）：
// 不需要人操作，自动模拟“在登录页停一段时间 → 账号登录 → 备密钥 → 进入主界面”，
// 期间不断制造垃圾让内存回收频繁发生，用来在真机上验证登录到主界面这一段不闪退。
// 登录走的是登录页上“登录”按钮的同一个处理函数；网关是内存里的假网关，
// 不连接任何服务器，不读写安全存储。
//
// 构建：AIP_ID_SUFFIX=.selftest AIP_LABEL=AIP自检 flutter build apk --release \
//        --dart-define=AIP_SELFTEST=true [--dart-define=AIP_SELFTEST_WAIT=25]
// 观察：adb logcat | grep AIP-SELFTEST   （最后一行是 PASS 即通过）
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'aip_secure_store.dart';
import 'aip_session.dart';
import 'gateway_api.dart';

const bool kAipSelfTest = bool.fromEnvironment('AIP_SELFTEST');
const int kAipSelfTestWait = int.fromEnvironment(
  'AIP_SELFTEST_WAIT',
  defaultValue: 25,
);

/// 假网关返回的账号编号、已有密钥的编号、分组编号（密钥编号 0 表示账号下没有密钥）。
const int kAipSelfTestUserId = int.fromEnvironment(
  'AIP_SELFTEST_USER_ID',
  defaultValue: 7,
);
const int kAipSelfTestKeyId = int.fromEnvironment(
  'AIP_SELFTEST_KEY_ID',
  defaultValue: 101,
);
const int kAipSelfTestGroupId = int.fromEnvironment(
  'AIP_SELFTEST_GROUP_ID',
  defaultValue: 1,
);

/// 用真实的安全存储来写（读永远返回空，保证每次自检都从“未登录”开始）。
/// 真实的写入要和系统来回一趟，登录流程会在那里停上几十到几百毫秒——
/// 假的内存存储没有这段等待，复现不了“等待期间发生内存回收”的情况。
const bool kAipSelfTestRealStore = bool.fromEnvironment(
  'AIP_SELFTEST_REAL_STORE',
);

class _WriteOnlyRealStore implements AipSecureStore {
  const _WriteOnlyRealStore();
  static const _real = FlutterAipSecureStore();

  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String value) async {
    final sw = Stopwatch()..start();
    await _real.write(key, value);
    AipSelfTest.log('secure-store write took ${sw.elapsedMilliseconds}ms');
  }

  @override
  Future<void> delete(String key) => _real.delete(key);

  @override
  Future<void> clear() => _real.clear();
}

abstract final class AipSelfTest {
  static final List<Object> _keep = <Object>[];
  static int _ticks = 0;
  static int _requests = 0;

  static void log(String message) {
    // ignore: avoid_print
    print('AIP-SELFTEST $message');
  }

  static AipSession newSession() => AipSession(
    store: kAipSelfTestRealStore
        ? const _WriteOnlyRealStore()
        : MemoryAipSecureStore(),
    api: GatewayApi(client: MockClient(_handle)),
    deviceModel: () async => 'SelfTest',
  );

  static Future<http.Response> _handle(http.Request req) async {
    _requests++;
    // 模拟真实网络的延迟
    await Future<void>.delayed(
      Duration(milliseconds: 150 + (_requests % 4) * 120),
    );
    final path = req.url.path;
    Object? data;
    if (path == '/api/v1/auth/login' || path == '/api/v1/auth/refresh') {
      data = {
        'access_token': 'access-$_requests',
        'refresh_token': 'refresh-$_requests',
        'expires_in': 3600,
        'user': {
          'id': kAipSelfTestUserId,
          'email': 'selftest@example.com',
          'username': 'selftest',
        },
      };
    } else if (path == '/api/v1/keys' && req.method == 'GET') {
      // 默认模拟“账号下已经有这台手机的专用密钥”（复用的路径，真实账号第二次登录走的就是它）；
      // 编号可以用编译参数指定，用来试不同的数值。
      data = {
        'items': kAipSelfTestKeyId <= 0
            ? <Object>[]
            : [
                {
                  'id': kAipSelfTestKeyId,
                  'name': buildPhoneKeyName(AipApp.claude, 'SelfTest'),
                  'key': 'sk-selftest-claude-0000000000000000',
                  'status': 'active',
                  'group_id': kAipSelfTestGroupId,
                },
                {
                  'id': kAipSelfTestKeyId + 1024,
                  'name': buildPhoneKeyName(AipApp.gpt, 'SelfTest'),
                  'key': 'sk-selftest-gpt-0000000000000000',
                  'status': 'active',
                  'group_id': kAipSelfTestGroupId + 16,
                },
              ],
        'total': 2,
      };
    } else if (path == '/api/v1/groups/available') {
      data = [
        {
          'id': kAipSelfTestGroupId,
          'name': 'Claude-1',
          'platform': 'anthropic',
          'status': 'active',
        },
        {
          'id': kAipSelfTestGroupId + 16,
          'name': 'GPT-1',
          'platform': 'openai',
          'status': 'active',
        },
      ];
    } else if (path == '/api/v1/keys' && req.method == 'POST') {
      final m = jsonDecode(req.body) as Map<String, dynamic>;
      final gid = m['group_id'];
      data = {
        'id': 100 + _requests,
        'name': m['name'],
        'key': 'sk-selftest-${gid == 2 ? 'gpt' : 'claude'}-0000000000000000',
        'status': 'active',
        'group_id': gid,
      };
    } else if (path == '/v1/models') {
      final gpt = (req.headers['authorization'] ?? '').contains('gpt');
      return http.Response(
        jsonEncode({
          'data': [
            for (final id
                in gpt
                    ? ['gpt-6.1-sol', 'gpt-5.6']
                    : ['claude-opus-5-5', 'claude-sonnet-5-5'])
              {'id': id, 'object': 'model'},
          ],
        }),
        200,
      );
    } else if (path == '/api/v1/user/profile') {
      data = {
        'id': kAipSelfTestUserId,
        'email': 'selftest@example.com',
        'username': 'selftest',
        'balance': 1.5,
      };
    } else if (path == '/api/v1/usage/dashboard/stats') {
      data = {'today_actual_cost': 0, 'today_tokens': 0, 'today_requests': 0};
    } else {
      return http.Response(jsonEncode({'code': 404, 'message': 'x'}), 404);
    }
    return http.Response(
      jsonEncode({'code': 0, 'message': 'ok', 'data': data}),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }

  /// 不断分配短命对象（外加少量活过几轮回收的），逼出频繁的新生代回收。
  static void _churn(Timer _) {
    _ticks++;
    final junk = <List<int>>[];
    for (var i = 0; i < 400; i++) {
      junk.add(List<int>.generate(512, (j) => i * j));
    }
    _keep.add(junk.sublist(0, 4));
    if (_keep.length > 64) _keep.removeRange(0, 32);
  }

  /// 登录页显示之后调用：开始制造内存压力。
  static void arm() {
    log('start wait=${kAipSelfTestWait}s');
    Timer.periodic(const Duration(milliseconds: 40), _churn);
  }

  /// 登录页自己调用：到时间后替用户“点登录”。
  static void armPage(Future<void> Function() tapLogin) {
    Timer(const Duration(seconds: kAipSelfTestWait), () async {
      log('tapping login, ticks=$_ticks');
      try {
        await tapLogin();
        log('login handler returned requests=$_requests');
      } catch (e) {
        log('login FAILED ${e.runtimeType}');
      }
    });
  }

  static void reachedMainApp() {
    log('reached runApp(MyApp)');
    var n = 0;
    Timer.periodic(const Duration(seconds: 5), (t) {
      n++;
      log('alive ${n * 5}s after main app ticks=$_ticks requests=$_requests');
      if (n >= 8) {
        t.cancel();
        log('PASS');
      }
    });
  }
}
