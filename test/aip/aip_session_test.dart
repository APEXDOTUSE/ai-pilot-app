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
        'name': '已停用分组',
        'platform': 'anthropic',
        'status': 'inactive',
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

    test('0.2.9：带 claude_code_only 的 Anthropic 分组也可选；默认优先不带此限制的，多个分组时按名称选', () async {
      gw.groups = [
        {
          'id': 5,
          'name': 'Claude-CC',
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

      // 名字叫 Claude-CC 但带 claude_code_only 标记：默认不选它，选不带限制、按名称猜中的 Claude-2
      expect(gw.keys.single['group_id'], 7);
      expect(
        eligibleGroups(
          gw.groups.map(GatewayGroup.fromJson).toList(),
          AipApp.claude,
        ).map((g) => g.id),
        [5, 6, 7],
      );
    });

    test('0.2.9：只有带 claude_code_only 的 Anthropic 分组时照样选（开着 Claude Code 模拟即可使用）', () async {
      gw.groups = [
        {
          'id': 5,
          'name': 'Claude-1',
          'platform': 'anthropic',
          'status': 'active',
          'claude_code_only': true,
        },
        {
          'id': 6,
          'name': 'Claude-100',
          'platform': 'anthropic',
          'status': 'active',
          'claude_code_only': true,
        },
      ];
      final s = newSession();
      await s.login(gw.email, gw.password);

      expect(gw.keys.single['group_id'], 5);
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

    test('0.2.15 登录失效后每次请求失败都换一个新序号（界面据此再次提示）；重新登录后不再算失效', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      expect(s.sessionLostSeq, 0);

      gw.validAccess.clear();
      gw.refreshRejectReason = 'TOKEN_REVOKED';
      await expectLater(
        s.call('GET', '/user/profile'),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'NO_SESSION')),
      );
      expect(s.sessionLost, isTrue);
      expect(s.sessionLostSeq, 1);

      // 用户点了“稍后”之后又失败一次：序号增加，并通知界面（可以再提示一次）
      var notified = 0;
      s.addListener(() => notified++);
      await expectLater(
        s.call('GET', '/user/profile'),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'NO_SESSION')),
      );
      expect(s.sessionLostSeq, 2);
      expect(notified, greaterThan(0));

      // 重新登录成功：不再算失效；序号只增不减（下次登录失效还会是新的序号）
      gw.refreshRejectReason = null;
      await s.login(gw.email, gw.password);
      expect(s.sessionLost, isFalse);
      expect(s.sessionLostSeq, greaterThanOrEqualTo(2));

      gw.validAccess.clear();
      gw.refreshRejectReason = 'TOKEN_REVOKED';
      await expectLater(
        s.call('GET', '/user/profile'),
        throwsA(isA<ApiError>()),
      );
      expect(s.sessionLost, isTrue);
      expect(s.sessionLostSeq, greaterThan(2));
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

    test('0.2.15 内容损坏：只清掉自己的会话，其他安全存储键（如备份加密密码）保留', () async {
      store.values[AipSession.storageKey] = '{"mode":"account","refresh":';
      store.values['kelivo.backup.encryption_password'] = 'backup-secret';
      store.values['other'] = 'x';
      final s = newSession();
      expect(await s.load(), isTrue);
      expect(s.isLoggedIn, isFalse);
      expect(s.data, isNull);
      expect(store.values.containsKey(AipSession.storageKey), isFalse);
      expect(store.values['kelivo.backup.encryption_password'], 'backup-secret');
      expect(store.values['other'], 'x');
    });

    test('读取时抛异常（密钥库失效）：只删自己的会话键，回登录页', () async {
      final broken = _ThrowingStore();
      final s = AipSession(
        store: broken,
        api: GatewayApi(client: gw.client()),
      );
      expect(await s.load(), isTrue);
      expect(s.isLoggedIn, isFalse);
      expect(broken.deleted, [AipSession.storageKey]);
      expect(broken.cleared, isFalse);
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

  group('切换分组', () {
    void addClaude2() => gw.groups.add({
      'id': 3,
      'name': 'Claude-2',
      'platform': 'anthropic',
      'status': 'active',
    });

    test('可选分组和当前分组：Claude、GPT 各自列，规则同默认选组', () async {
      addClaude2();
      gw.groups.add({
        'id': 4,
        'name': 'CC 专用',
        'platform': 'anthropic',
        'status': 'active',
        'claude_code_only': true,
      });
      gw.groups.add({
        'id': 5,
        'name': 'Gemini',
        'platform': 'gemini',
        'status': 'active',
      });
      gw.groups.add({
        'id': 6,
        'name': 'GPT-2',
        'platform': 'openai',
        'status': 'active',
      });
      final s = newSession();
      await s.login(gw.email, gw.password);

      final v = (await s.loadGroups())!;
      // 0.2.9：带 claude_code_only 的分组（4）也列出来，界面上会标注“需开启 Claude Code 模拟”
      expect(v[AipApp.claude]!.options.map((g) => g.id), [1, 3, 4]);
      expect(v[AipApp.claude]!.current!.name, 'Claude-1');
      expect(v[AipApp.gpt]!.options.map((g) => g.id), [2, 6]);
      expect(v[AipApp.gpt]!.current!.name, 'GPT-1');
    });

    test('切换：移动密钥（密钥不变），保存后重启仍是新分组，核对密钥不会移回去', () async {
      addClaude2();
      final s = newSession();
      await s.login(gw.email, gw.password);
      final key = s.keyFor(AipApp.claude);
      final keyId = s.data!.keyIds[AipApp.claude]!;
      final target = (await s.loadGroups())![AipApp.claude]!.options
          .firstWhere((g) => g.id == 3);

      await s.setGroup(AipApp.claude, target);

      expect(gw.count('PUT /api/v1/keys/$keyId'), 1);
      expect(gw.count('POST /api/v1/keys'), 2); // 登录时建的两把，没有新建
      expect(s.keyFor(AipApp.claude), key);
      expect(s.data!.keyIds[AipApp.claude], keyId);
      expect(
        gw.keys.firstWhere((k) => k['id'] == keyId)['group_id'],
        3,
      );
      expect(s.data!.groupIds[AipApp.claude], 3);
      // 保存进了安全存储
      final saved = jsonDecode(store.values[AipSession.storageKey]!) as Map;
      expect((saved['groupIds'] as Map)['claude'], 3);

      // 重启：读回会话，当前分组就是新选的
      final again = newSession();
      await again.load();
      final v = (await again.loadGroups())!;
      expect(v[AipApp.claude]!.current!.id, 3);
      // 启动后核对密钥：留在新分组，不换密钥
      await again.recheckKeys();
      expect(
        gw.keys.firstWhere((k) => k['id'] == keyId)['group_id'],
        3,
      );
      expect(again.keyFor(AipApp.claude), key);
      expect(gw.count('POST /api/v1/keys'), 2);
    });

    test('移动不了就新建一把再删旧的', () async {
      addClaude2();
      gw.rejectKeyUpdate = true;
      final s = newSession();
      await s.login(gw.email, gw.password);
      final oldKey = s.keyFor(AipApp.claude);
      final oldId = s.data!.keyIds[AipApp.claude]!;
      final target = (await s.loadGroups())![AipApp.claude]!.options
          .firstWhere((g) => g.id == 3);

      await s.setGroup(AipApp.claude, target);

      expect(gw.count('PUT /api/v1/keys/$oldId'), 1);
      expect(gw.count('DELETE /api/v1/keys/$oldId'), 1);
      expect(gw.keys.where((k) => k['id'] == oldId), isEmpty);
      final newId = s.data!.keyIds[AipApp.claude]!;
      expect(newId, isNot(oldId));
      expect(s.keyFor(AipApp.claude), isNot(oldKey));
      final row = gw.keys.firstWhere((k) => k['id'] == newId);
      expect(row['group_id'], 3);
      expect(row['name'], 'AI Pilot · 手机 · Claude · Xiaomi 23049PCD8C');
      expect(s.data!.groupIds[AipApp.claude], 3);
      // GPT 不受影响
      expect(s.data!.groupIds[AipApp.gpt], 2);
      expect(gw.count('POST /api/v1/keys'), 3);
    });

    test('旧密钥删不掉：新密钥照常用，切换算成功', () async {
      addClaude2();
      gw.rejectKeyUpdate = true;
      gw.rejectKeyDelete = true;
      final s = newSession();
      await s.login(gw.email, gw.password);
      final target = (await s.loadGroups())![AipApp.claude]!.options
          .firstWhere((g) => g.id == 3);

      await s.setGroup(AipApp.claude, target);

      final newId = s.data!.keyIds[AipApp.claude]!;
      expect(gw.keys.firstWhere((k) => k['id'] == newId)['group_id'], 3);
      expect(s.keyFor(AipApp.claude), isNotEmpty);
      expect(s.data!.groupIds[AipApp.claude], 3);
    });

    test('新建也失败：报错，原密钥和原分组不变', () async {
      addClaude2();
      final s = newSession();
      await s.login(gw.email, gw.password);
      gw.rejectKeyUpdate = true;
      gw.rejectKeyCreate = true;
      final key = s.keyFor(AipApp.claude);
      final id = s.data!.keyIds[AipApp.claude]!;
      final target = (await s.loadGroups())![AipApp.claude]!.options
          .firstWhere((g) => g.id == 3);

      await expectLater(
        s.setGroup(AipApp.claude, target),
        throwsA(isA<ApiError>()),
      );
      expect(s.keyFor(AipApp.claude), key);
      expect(s.data!.keyIds[AipApp.claude], id);
      expect(s.data!.groupIds[AipApp.claude], 1);
    });

    test('0.2.9：Claude 可以选 claude_code_only 的 Anthropic 分组（移动密钥、保存）；GPT 仍不行', () async {
      gw.groups.add({
        'id': 4,
        'name': 'Claude-100',
        'platform': 'anthropic',
        'status': 'active',
        'claude_code_only': true,
      });
      final s = newSession();
      await s.login(gw.email, gw.password);
      final key = s.keyFor(AipApp.claude);
      final keyId = s.data!.keyIds[AipApp.claude]!;
      final target = (await s.loadGroups())![AipApp.claude]!.options
          .firstWhere((g) => g.id == 4);
      expect(target.claudeCodeOnly, isTrue);

      await s.setGroup(AipApp.claude, target);

      expect(s.data!.groupIds[AipApp.claude], 4);
      expect(s.keyFor(AipApp.claude), key);
      expect(gw.keys.firstWhere((k) => k['id'] == keyId)['group_id'], 4);

      // GPT 不能选 Claude 的分组（哪怕 claude_code_only 对 Claude 可用）
      await expectLater(
        s.setGroup(AipApp.gpt, target),
        throwsA(
          isA<ApiError>().having((e) => e.code, 'code', 'BAD_GROUP'),
        ),
      );
    });

    test('不适用于该应用的分组不能选，不发任何请求', () async {
      final s = newSession();
      await s.login(gw.email, gw.password);
      final before = gw.requests.length;

      await expectLater(
        s.setGroup(
          AipApp.claude,
          const GatewayGroup(
            id: 2,
            name: 'GPT-1',
            platform: 'openai',
            status: 'active',
          ),
        ),
        throwsA(
          isA<ApiError>().having((e) => e.code, 'code', 'BAD_GROUP'),
        ),
      );
      await expectLater(
        s.setGroup(
          AipApp.gpt,
          const GatewayGroup(
            id: 1,
            name: 'Claude-1',
            platform: 'anthropic',
            status: 'active',
          ),
        ),
        throwsA(
          isA<ApiError>().having((e) => e.code, 'code', 'BAD_GROUP'),
        ),
      );
      expect(gw.requests.length, before);
    });

    test('选过的分组后来没了：核对密钥时按默认规则重选并记下来', () async {
      addClaude2();
      final s = newSession();
      await s.login(gw.email, gw.password);
      final target = (await s.loadGroups())![AipApp.claude]!.options
          .firstWhere((g) => g.id == 3);
      await s.setGroup(AipApp.claude, target);
      // 平台上这个分组下线了
      gw.groups.removeWhere((g) => g['id'] == 3);

      await s.recheckKeys();

      expect(s.data!.groupIds[AipApp.claude], 1);
      expect(
        gw.keys.firstWhere((k) => k['id'] == s.data!.keyIds[AipApp.claude])['group_id'],
        1,
      );
    });

    test('API 密钥登录：没有分组可切换', () async {
      final key = gw.addKey('my key', 1);
      final s = newSession();
      await s.loginWithKeys([key]);

      expect(await s.loadGroups(), isNull);
      await expectLater(
        s.setGroup(
          AipApp.claude,
          const GatewayGroup(
            id: 1,
            name: 'Claude-1',
            platform: 'anthropic',
            status: 'active',
          ),
        ),
        throwsA(
          isA<ApiError>().having((e) => e.code, 'code', 'KEY_MODE'),
        ),
      );
    });
  });
}

class _ThrowingStore implements AipSecureStore {
  bool cleared = false;
  final List<String> deleted = <String>[];

  @override
  Future<String?> read(String key) async => throw StateError('keystore');

  @override
  Future<void> write(String key, String value) async {}

  @override
  Future<void> delete(String key) async => deleted.add(key);

  @override
  Future<void> clear() async => cleared = true;
}
