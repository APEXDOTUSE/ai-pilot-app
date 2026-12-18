import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/core/providers/user_provider.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeGateway gw;
  late MemoryAipSecureStore store;

  AipSession newSession() => AipSession(
    store: store,
    api: GatewayApi(client: gw.client()),
    deviceModel: () async => 'Pixel 9',
  );

  setUp(() {
    gw = FakeGateway();
    store = MemoryAipSecureStore();
  });

  group('昵称取自登录账号', () {
    test('平台账号：用平台上的用户名', () async {
      gw.username = 'littlez';
      final s = newSession();
      await s.login(gw.email, gw.password);
      expect(s.accountName, 'littlez');
    });

    test('平台上没填用户名：用邮箱 @ 前面的部分', () async {
      gw.username = '';
      gw.email = 'zhang.san@example.com';
      final s = newSession();
      await s.login(gw.email, gw.password);
      expect(s.accountName, 'zhang.san');
    });

    test('用 API 密钥登录：显示“API 密钥用户”', () async {
      const key = 'sk-claude-0123456789abcdef';
      gw.keyModels[key] = ['claude-opus-5-5'];
      final s = newSession();
      await s.loginWithKeys([key]);
      expect(s.accountName, 'API 密钥用户');
      // 密钥登录没有账号资料可取
      expect(await s.refreshProfile(), isFalse);
      expect(gw.log.any((e) => e.contains('/api/v1/')), isFalse);
    });

    test('启动时从平台刷新：网站上改了用户名，这里跟着变，重启后还在', () async {
      gw.username = 'old-name';
      final s = newSession();
      await s.login(gw.email, gw.password);
      expect(s.accountName, 'old-name');

      gw.username = 'new-name';
      expect(await s.refreshProfile(), isTrue);
      expect(s.accountName, 'new-name');
      // 没变化时不重复保存
      expect(await s.refreshProfile(), isFalse);

      final again = newSession();
      await again.load();
      expect(again.accountName, 'new-name');
      expect(again.scopeId, 'u42');
    });

    test('断网时刷新不了：保持原来的名字', () async {
      gw.username = 'littlez';
      final s = newSession();
      await s.login(gw.email, gw.password);
      gw.offline = true;
      expect(await s.refreshProfile(), isFalse);
      expect(s.accountName, 'littlez');
    });
  });

  group('App 里的昵称', () {
    test('数据读出来之前就显示账号名，不显示上游默认的“用户”', () async {
      final harness = await createBusinessTestHarness();
      final user = UserProvider(
        preferences: harness.preferences,
        initialName: 'littlez',
      );
      expect(user.name, 'littlez');
      await user.loaded;
      expect(user.name, 'littlez');
    });

    test('自动填成账号名，并保存下来', () async {
      final harness = await createBusinessTestHarness();
      final user = UserProvider(preferences: harness.preferences);
      await user.applyAccountName('littlez');
      expect(user.name, 'littlez');
      expect(harness.preferences.getString('user_name'), 'littlez');

      final reloaded = UserProvider(preferences: harness.preferences);
      await reloaded.loaded;
      expect(reloaded.name, 'littlez');
    });

    test('平台上改了用户名：自动填的昵称跟着变', () async {
      final harness = await createBusinessTestHarness();
      final user = UserProvider(preferences: harness.preferences);
      await user.applyAccountName('old-name');
      await user.applyAccountName('new-name');
      expect(user.name, 'new-name');
    });

    test('用户自己在侧栏改过昵称：不覆盖', () async {
      final harness = await createBusinessTestHarness();
      final user = UserProvider(preferences: harness.preferences);
      await user.applyAccountName('littlez');
      await user.setName('老张');
      await user.applyAccountName('littlez');
      await user.applyAccountName('another-name');
      expect(user.name, '老张');

      final reloaded = UserProvider(preferences: harness.preferences);
      await reloaded.applyAccountName('another-name');
      expect(reloaded.name, '老张');
    });

    test('升级前留下的默认昵称“用户”会被换成账号名', () async {
      // 0.1.1 及以前从没写入过昵称（默认名只在内存里），所以这里是空的
      final harness = await createBusinessTestHarness();
      final user = UserProvider(preferences: harness.preferences);
      await user.loaded;
      user.setDefaultNameIfUnset('用户');
      expect(user.name, '用户');
      await user.applyAccountName('littlez');
      expect(user.name, 'littlez');
    });
  });
}
