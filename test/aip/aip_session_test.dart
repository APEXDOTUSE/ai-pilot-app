import 'dart:convert';

import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/aip_usage.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_gateway.dart';

void main() {
  late FakeGateway gw;
  late MemoryAipSecureStore store;
  late DateTime now;

  AipSession newSession({String model = 'Xiaomi 23049PCD8C'}) => AipSession(
    store: store,
    api: GatewayApi(client: gw.client()),
    deviceModel: () async => model,
    now: () => now,
  );

  setUp(() {
    gw = FakeGateway();
    store = MemoryAipSecureStore();
    now = DateTime(2026, 11, 25, 12);
  });

  group('平台账号登录', () {
    test('登录后为这台手机新建 Claude、GPT 两把专用密钥，分组照规则', () async {
      final s = newSession();
      expect(await s.login(gw.email, gw.password), isNull);

      expect(s.isLoggedIn, isTrue);
      expect(s.mode, AipLoginMode.account);
      expect(gw.keys.map((k) => k['name']), [
        'AI Pilot · 手机 · Claude · Xiaomi 23049PCD8C',
        'AI Pilot · 手机 · GPT · Xiaomi 23049PCD8C',
      ]);
      expect(gw.keys[0]['group_id'], 1);
      expect(gw.keys[1]['group_id'], 2);
      expect(s.keyFor(AipApp.claude), gw.keys[0]['key']);
      expect(s.keyFor(AipApp.gpt), gw.keys[1]['key']);
      expect(s.scopeId, 'u42');
      expect(s.displayName, gw.email);
    });

    test('凭证只进安全存储：有续期令牌和密钥，没有密码', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);

      expect(store.values.keys, [AipSession.storageKey]);
      final raw = store.values[AipSession.storageKey]!;
      expect(raw.contains(gw.password), isFalse);
      final saved = jsonDecode(raw) as Map<String, dynamic>;
      expect(saved['mode'], 'account');
      expect(saved['refresh'], startsWith('refresh-'));
      expect((saved['keys'] as Map)['claude'], s.keyFor(AipApp.claude));
      // 访问令牌只在内存里
      expect(raw.contains('access-'), isFalse);
    });

    test('已有同名专用密钥就复用，不重复建', () async {
      final claude = gw.addKey('AI Pilot · 手机 · Claude · Pixel 9', 1);
      final gpt = gw.addKey('AI Pilot · 手机 · GPT · Pixel 9', 2);
      // 电脑上的密钥、别的手机的密钥都不碰
      gw.addKey('AI Pilot · Claude · DESKTOP-1 · a1b2c3', 1);
      gw.addKey('AI Pilot · 手机 · Claude · Mate 70', 1);

      final s = newSession(model: 'Pixel 9');
      await s.login(gw.email, gw.password);

      expect(gw.count('POST /api/v1/keys'), 0);
      expect(s.keyFor(AipApp.claude), claude);
      expect(s.keyFor(AipApp.gpt), gpt);
      expect(gw.keys, hasLength(4));
    });

    test('同名密钥已停用或已失效时新建一把', () async {
      gw.addKey('AI Pilot · 手机 · Claude · Pixel 9', 1, status: 'inactive');
      final s = newSession(model: 'Pixel 9');
      await s.login(gw.email, gw.password);

      expect(gw.count('POST /api/v1/keys'), 2);
      expect(s.keyFor(AipApp.claude), isNot(gw.keys.first['key']));
    });

    test('同名密钥在不可用的分组里：移到可用分组', () async {
      gw.groups.add({
        'id': 9,
        'name': 'Claude Code 专用',
        'platform': 'anthropic',
        'status': 'active',
        'claude_code_only': true,
      });
      final key = gw.addKey('AI Pilot · 手机 · Claude · Pixel 9', 9);
      final s = newSession(model: 'Pixel 9');
      await s.login(gw.email, gw.password);

      expect(gw.keys.first['group_id'], 1);
      expect(s.keyFor(AipApp.claude), key);
      expect(gw.count('POST /api/v1/keys'), 1); // 只为 GPT 新建
    });

    test('账号没有 OpenAI 分组时只备 Claude 密钥', () async {
      gw.groups.removeWhere((g) => g['platform'] == 'openai');
      final s = newSession();
      await s.login(gw.email, gw.password);

      expect(s.keyFor(AipApp.claude), isNotEmpty);
      expect(s.keyFor(AipApp.gpt), isEmpty);
      expect(gw.keys, hasLength(1));
    });

    test('“仅限 Claude Code”的分组不用；多个分组时按名称选', () async {
      gw.groups = [
        {
          'id': 5,
          'name': 'CC-Only',
          'platform': 'anthropic',
          'status': 'active',
          'claude_code_only': true,
        },
        {'id': 6, 'name': '备用线路', 'platform': 'anthropic', 'status': 'active'},
        {
          'id': 7,
          'name': 'Claude-2',
          'platform': 'anthropic',
          'status': 'active',
        },
        {'id': 8, 'name': 'Gemini', 'platform': 'gemini', 'status': 'active'},
      ];
      final s = newSession();
      await s.login(gw.email, gw.password);

      expect(gw.keys.single['group_id'], 7);
    });

    test('没有任何可用分组：登录不成功，什么都不保存', () async {
      gw.groups = [
        {'id': 8, 'name': 'Gemini', 'platform': 'gemini', 'status': 'active'},
      ];
      final s = newSession();
      await expectLater(
        s.login(gw.email, gw.password),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'GROUP')),
      );
      expect(s.isLoggedIn, isFalse);
      expect(store.values, isEmpty);
    });

    test('密码错误给中文说明', () async {
      final s = newSession();
      await expectLater(
        s.login(gw.email, 'wrong'),
        throwsA(
          isA<ApiError>().having(
            (e) => e.message,
            'message',
            '邮箱或密码不正确，请核对后重试。',
          ),
        ),
      );
      expect(store.values, isEmpty);
    });

    test('账号停用', () async {
      gw.userInactive = true;
      final s = newSession();
      await expectLater(
        s.login(gw.email, gw.password),
        throwsA(
          isA<ApiError>().having((e) => e.message, 'message', '该账号已被停用，请联系客服。'),
        ),
      );
    });

    test('两步验证：先要验证码，验证码错了能重试', () async {
      gw.require2fa = true;
      final s = newSession();
      final temp = await s.login(gw.email, gw.password);
      expect(temp, 'temp-1');
      expect(s.isLoggedIn, isFalse);

      await expectLater(
        s.login2fa(temp!, '000000', gw.email),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', '2FA_CODE')),
      );
      expect(s.isLoggedIn, isFalse);

      await s.login2fa(temp, gw.totp, gw.email);
      expect(s.isLoggedIn, isTrue);
      expect(s.keyFor(AipApp.claude), isNotEmpty);
    });

    test('连不上平台', () async {
      gw.offline = true;
      final s = newSession();
      await expectLater(
        s.login(gw.email, gw.password),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'NETWORK')),
      );
    });
  });

  group('令牌续期', () {
    test('重新打开 App：从安全存储恢复，用续期令牌换新的访问令牌', () async {
      await newSession().login(gw.email, gw.password);

      final s = newSession();
      await s.load();
      expect(s.isLoggedIn, isTrue);
      expect(s.scopeId, 'u42');
      final before = gw.count('POST /api/v1/auth/refresh');
      final profile = await s.call('GET', '/user/profile');
      expect((profile as Map)['balance'], 12.5);
      expect(gw.count('POST /api/v1/auth/refresh'), before + 1);
      // 平台换了新的续期令牌：存下新的
      final saved = jsonDecode(store.values[AipSession.storageKey]!) as Map;
      expect(gw.validRefresh.contains(saved['refresh']), isTrue);
    });

    test('几个请求同时过期时只续一次', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      now = now.add(const Duration(hours: 2));
      final before = gw.count('POST /api/v1/auth/refresh');

      await Future.wait([
        s.call('GET', '/user/profile'),
        s.call('GET', '/usage/dashboard/stats'),
        s.call('GET', '/groups/available'),
      ]);
      expect(gw.count('POST /api/v1/auth/refresh'), before + 1);
    });

    test('访问令牌被平台提前作废（401）：续一次再试', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      gw.validAccess.clear();

      final profile = await s.call('GET', '/user/profile');
      expect((profile as Map)['email'], gw.email);
    });

    test('续期被拒绝：登录失效，清掉续期令牌，提示重新登录', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      final claudeKey = s.keyFor(AipApp.claude);
      gw.validAccess.clear();
      gw.refreshRejectReason = 'TOKEN_REVOKED';
      var notified = 0;
      s.addListener(() => notified++);

      await expectLater(
        s.call('GET', '/user/profile'),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'NO_SESSION')),
      );
      expect(s.sessionLost, isTrue);
      expect(s.sessionLostText, kRevokedText);
      expect(notified, greaterThan(0));
      final saved = jsonDecode(store.values[AipSession.storageKey]!) as Map;
      expect(saved['refresh'], '');
      // 下次打开要重新登录；失效的会话从安全存储里清掉，并告诉登录页“之前登录过”
      final again = newSession();
      expect(await again.load(), isTrue);
      expect(again.isLoggedIn, isFalse);
      expect(store.values, isEmpty);
      // 这一次运行里密钥还在，正在进行的聊天不会突然中断
      expect(s.keyFor(AipApp.claude), claudeKey);
    });
  });

  group('启动后核对专用密钥', () {
    test('密钥在平台上被删了：重新备一把', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      final old = s.keyFor(AipApp.claude);
      gw.keys.removeWhere((k) => k['key'] == old);
      gw.keyModels.remove(old);

      expect(await s.recheckKeys(), isTrue);
      expect(s.keyFor(AipApp.claude), isNot(old));
      expect(s.keyFor(AipApp.claude), isNotEmpty);
    });

    test('密钥没问题：不新建，不改动', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      final posts = gw.count('POST /api/v1/keys');

      expect(await s.recheckKeys(), isFalse);
      expect(gw.count('POST /api/v1/keys'), posts);
    });

    test('余额不足时密钥没坏，照常复用', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      gw.keyRejects[s.keyFor(AipApp.claude)] = 'INSUFFICIENT_BALANCE';
      final posts = gw.count('POST /api/v1/keys');

      expect(await s.recheckKeys(), isFalse);
      expect(gw.count('POST /api/v1/keys'), posts);
    });

    test('断网时保持现状', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      final key = s.keyFor(AipApp.claude);
      gw.offline = true;

      expect(await s.recheckKeys(), isFalse);
      expect(s.keyFor(AipApp.claude), key);
    });
  });

  group('API 密钥登录', () {
    test('一把 Claude 分组的密钥：只有 Claude 可用', () async {
      const key = 'sk-claude-0123456789abcdef';
      gw.keyModels[key] = ['claude-opus-5-5', 'claude-haiku-5-5'];
      final s = newSession();
      await s.loginWithKeys([key]);

      expect(s.isLoggedIn, isTrue);
      expect(s.keyMode, isTrue);
      expect(s.keyFor(AipApp.claude), key);
      expect(s.keyFor(AipApp.gpt), isEmpty);
      expect(s.scopeId, startsWith('k'));
      expect(s.scopeId.contains('claude'), isFalse);
      expect(s.displayName, 'API 密钥 …cdef');
      // 不碰账号接口
      expect(gw.log.any((e) => e.contains('/api/v1/')), isFalse);
    });

    test('两把密钥：Claude、GPT 各一把', () async {
      const a = 'sk-claude-0123456789abcdef';
      const b = 'sk-openai-0123456789abcdef';
      gw.keyModels[a] = ['claude-opus-5-5'];
      gw.keyModels[b] = ['gpt-6.1-sol'];
      final s = newSession();
      await s.loginWithKeys([' $a ', b]);

      expect(s.keyFor(AipApp.claude), a);
      expect(s.keyFor(AipApp.gpt), b);

      final again = newSession();
      await again.load();
      expect(again.isLoggedIn, isTrue);
      expect(again.scopeId, s.scopeId);
    });

    test('格式不对不发请求', () async {
      final s = newSession();
      await expectLater(
        s.loginWithKeys(['not-a-key']),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'BAD_FORMAT')),
      );
      expect(gw.log, isEmpty);
    });

    test('密钥无效、余额不足、账号停用分别说明', () async {
      final s = newSession();
      await expectLater(
        s.loginWithKeys(['sk-unknown-0123456789abcdef']),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'BAD_KEY')),
      );
      gw.keyRejects['sk-poor-0123456789abcdefgh'] = 'INSUFFICIENT_BALANCE';
      await expectLater(
        s.loginWithKeys(['sk-poor-0123456789abcdefgh']),
        throwsA(
          isA<ApiError>().having((e) => e.message, 'message', kBalanceKeyText),
        ),
      );
      gw.keyRejects['sk-banned-0123456789abcdef'] = 'USER_INACTIVE';
      await expectLater(
        s.loginWithKeys(['sk-banned-0123456789abcdef']),
        throwsA(
          isA<ApiError>().having((e) => e.message, 'message', kInactiveKeyText),
        ),
      );
      expect(s.isLoggedIn, isFalse);
      expect(store.values, isEmpty);
    });

    test('分组不支持 Claude 和 GPT', () async {
      gw.keyModels['sk-gemini-0123456789abcdef'] = ['gemini-3-pro'];
      final s = newSession();
      await expectLater(
        s.loginWithKeys(['sk-gemini-0123456789abcdef']),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'NO_APPS')),
      );
    });

    test('两把里有一把不行：说明是第几把，什么都不保存', () async {
      gw.keyModels['sk-claude-0123456789abcdef'] = ['claude-opus-5-5'];
      final s = newSession();
      await expectLater(
        s.loginWithKeys([
          'sk-claude-0123456789abcdef',
          'sk-broken-0123456789abcdef',
        ]),
        throwsA(
          isA<ApiError>().having(
            (e) => e.message,
            'message',
            startsWith('第 2 把密钥：'),
          ),
        ),
      );
      expect(s.isLoggedIn, isFalse);
      expect(store.values, isEmpty);
    });

    test('密钥登录时不能调账号接口', () async {
      gw.keyModels['sk-claude-0123456789abcdef'] = ['claude-opus-5-5'];
      final s = newSession();
      await s.loginWithKeys(['sk-claude-0123456789abcdef']);
      await expectLater(
        s.call('GET', '/user/profile'),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'KEY_MODE')),
      );
    });
  });

  group('退出登录', () {
    test('清掉安全存储，并让平台撤销续期令牌', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      final saved = jsonDecode(store.values[AipSession.storageKey]!) as Map;
      final refresh = saved['refresh'] as String;
      final keysBefore = gw.keys.length;

      await s.logout();

      expect(store.values, isEmpty);
      expect(s.isLoggedIn, isFalse);
      expect(s.keyFor(AipApp.claude), isEmpty);
      expect(gw.validRefresh.contains(refresh), isFalse);
      // 专用密钥留在平台上，下次登录复用
      expect(gw.keys.length, keysBefore);

      final again = newSession();
      await again.load();
      expect(again.isLoggedIn, isFalse);
    });

    test('断网也能退出', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      gw.offline = true;
      await s.logout();
      expect(store.values, isEmpty);
    });

    test('不同账号的本地数据目录不同', () async {
      final a = newSession();
      await a.login(gw.email, gw.password);
      final scopeA = a.scopeId;
      await a.logout();

      gw.userId = 77;
      final b = newSession();
      await b.login(gw.email, gw.password);
      expect(b.scopeId, 'u77');
      expect(b.scopeId, isNot(scopeA));
    });
  });

  group('安全存储读不出来时', () {
    test('从没登录过：load 返回 false', () async {
      final s = newSession();
      expect(await s.load(), isFalse);
      expect(s.isLoggedIn, isFalse);
    });

    test('内容损坏：清空，回登录页，不带着坏状态继续', () async {
      store.values[AipSession.storageKey] = '{"mode":"account","refresh":';
      store.values['other'] = 'x';
      final s = newSession();
      expect(await s.load(), isTrue);
      expect(s.isLoggedIn, isFalse);
      expect(s.data, isNull);
      expect(store.values, isEmpty);
    });

    test('读取时抛异常（密钥库失效）：清空，回登录页', () async {
      final broken = _ThrowingStore();
      final s = AipSession(
        store: broken,
        api: GatewayApi(client: gw.client()),
      );
      expect(await s.load(), isTrue);
      expect(s.isLoggedIn, isFalse);
      expect(broken.cleared, isTrue);
    });

    test('正常保存的会话照常读出', () async {
      await newSession().login(gw.email, gw.password);
      final s = newSession();
      expect(await s.load(), isTrue);
      expect(s.isLoggedIn, isTrue);
    });
  });

  group('密钥名称', () {
    test('带“手机”和机型', () {
      expect(
        buildPhoneKeyName(AipApp.claude, 'HUAWEI Mate 70 Pro'),
        'AI Pilot · 手机 · Claude · HUAWEI Mate 70 Pro',
      );
      expect(
        buildPhoneKeyName(AipApp.gpt, ''),
        'AI Pilot · 手机 · GPT · Android',
      );
    });

    test('去掉平台不宜保存的字符，总长不超过 90 字节', () {
      final name = buildPhoneKeyName(
        AipApp.claude,
        '<b>我的 "手机" & \'平板\' · 测试\u0007${'很长的名字' * 20}',
      );
      expect(name.contains(RegExp('[<>&"\'\u0007]')), isFalse);
      expect(utf8.encode(name).length, lessThanOrEqualTo(90));
      expect(name, startsWith('AI Pilot · 手机 · Claude · b 我的 手机 平板 测试'));
    });
  });

  group('余额和今日用量', () {
    test('平台账号：账号余额和今日用量', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      final u = await fetchAipUsage(s);
      expect(u!.balance, 12.5);
      expect(u.todayCost, 0.42);
      expect(u.todayTokens, 12345);
      expect(u.todayRequests, 7);
    });

    test('密钥登录：不限额的密钥不显示余额，只显示今日用量', () async {
      const key = 'sk-claude-0123456789abcdef';
      gw.keyModels[key] = ['claude-opus-5-5'];
      gw.keyUsage[key] = {
        'mode': 'unrestricted',
        'balance': 999,
        'usage': {
          'today': {'actual_cost': 1.5, 'total_tokens': 2000, 'requests': 3},
        },
      };
      final s = newSession();
      await s.loginWithKeys([key]);
      final u = await fetchAipUsage(s);
      expect(u!.balance, isNull);
      expect(u.todayCost, 1.5);
      expect(u.todayTokens, 2000);
    });

    test('密钥登录：有限额的密钥显示剩余额度', () async {
      const key = 'sk-claude-0123456789abcdef';
      gw.keyModels[key] = ['claude-opus-5-5'];
      gw.keyUsage[key] = {
        'mode': 'quota_limited',
        'remaining': 4.25,
        'usage': {
          'today': {'actual_cost': 0.75, 'total_tokens': 10, 'requests': 1},
        },
      };
      final s = newSession();
      await s.loginWithKeys([key]);
      expect((await fetchAipUsage(s))!.balance, 4.25);
    });

    test('密钥登录查不到用量：不显示', () async {
      const key = 'sk-claude-0123456789abcdef';
      gw.keyModels[key] = ['claude-opus-5-5'];
      final s = newSession();
      await s.loginWithKeys([key]);
      expect(await fetchAipUsage(s), isNull);
    });

    test('金额和 token 的显示', () {
      expect(formatUsd(12.5), r'$12.50');
      expect(formatUsd(0.0042), r'$0.0042');
      expect(formatUsd(0), r'$0.00');
      expect(formatTokens(999), '999');
      expect(formatTokens(123456), '12.3 万');
    });
  });
}

class _ThrowingStore implements AipSecureStore {
  bool cleared = false;

  @override
  Future<String?> read(String key) async => throw StateError('keystore');

  @override
  Future<void> write(String key, String value) async {}

  @override
  Future<void> delete(String key) async {}

  @override
  Future<void> clear() async => cleared = true;
}
