import 'dart:async';

import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/aip/pages/aip_login_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_gateway.dart';

void main() {
  late FakeGateway gw;
  late MemoryAipSecureStore store;
  late AipSession session;
  late int loggedIn;

  setUp(() {
    gw = FakeGateway();
    store = MemoryAipSecureStore();
    session = AipSession(
      store: store,
      api: GatewayApi(client: gw.client()),
      deviceModel: () async => 'Pixel 9',
    );
    loggedIn = 0;
  });

  Future<void> pumpLogin(WidgetTester tester, {String? notice}) async {
    await tester.pumpWidget(
      AipLoginApp(
        session: session,
        onLoggedIn: () => loggedIn++,
        notice: notice,
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder field(String key) => find.byKey(ValueKey(key));

  testWidgets('打开就是登录页：两种登录方式，没有任何其他入口', (tester) async {
    await pumpLogin(tester);

    expect(find.text('AI Pilot'), findsOneWidget);
    expect(find.text('平台账号'), findsOneWidget);
    expect(find.text('API 密钥'), findsOneWidget);
    expect(field('aip-login-email'), findsOneWidget);
    expect(field('aip-login-password'), findsOneWidget);
    expect(find.text('登录'), findsOneWidget);
    // 登录页是整个应用唯一的页面：没有返回、没有抽屉、没有设置入口
    expect(find.byType(BackButton), findsNothing);
    expect(find.byType(Drawer), findsNothing);
    expect(find.byTooltip('设置'), findsNothing);
    // 界面上不显示网关以外的任何地址，也没有地址输入框
    expect(find.textContaining('http'), findsNothing);
    expect(find.byType(TextField), findsNWidgets(2));
    expect(loggedIn, 0);
  });

  testWidgets('平台账号登录成功', (tester) async {
    await pumpLogin(tester);
    await tester.enterText(field('aip-login-email'), gw.email);
    await tester.enterText(field('aip-login-password'), gw.password);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();

    expect(loggedIn, 1);
    expect(session.isLoggedIn, isTrue);
    expect(session.keyFor(AipApp.claude), isNotEmpty);
    expect(gw.keys.first['name'], 'AI Pilot · 手机 · Claude · Pixel 9');
    // 密码输入框已清空，安全存储里没有密码
    expect(
      tester.widget<TextField>(field('aip-login-password')).controller!.text,
      isEmpty,
    );
    expect(store.values.values.join().contains(gw.password), isFalse);
  });

  testWidgets('密码不对：显示中文说明，留在登录页', (tester) async {
    await pumpLogin(tester);
    await tester.enterText(field('aip-login-email'), gw.email);
    await tester.enterText(field('aip-login-password'), 'wrong-password');
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();

    expect(find.text('邮箱或密码不正确，请核对后重试。'), findsOneWidget);
    expect(loggedIn, 0);
    expect(session.isLoggedIn, isFalse);
    expect(store.values, isEmpty);
  });

  testWidgets('没填邮箱或密码时不发请求', (tester) async {
    await pumpLogin(tester);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    expect(find.text('请填写注册平台账号时使用的邮箱。'), findsOneWidget);

    await tester.enterText(field('aip-login-email'), gw.email);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    expect(find.text('请填写密码。'), findsOneWidget);
    expect(gw.log, isEmpty);
  });

  testWidgets('两步验证：输入 6 位验证码后登录', (tester) async {
    gw.require2fa = true;
    await pumpLogin(tester);
    await tester.enterText(field('aip-login-email'), gw.email);
    await tester.enterText(field('aip-login-password'), gw.password);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();

    expect(find.text('该账号开启了两步验证'), findsOneWidget);
    expect(loggedIn, 0);

    await tester.enterText(field('aip-login-code'), '000000');
    await tester.tap(find.text('验证并登录'));
    await tester.pumpAndSettle();
    expect(find.text('验证码不正确或已过期，请重新输入。'), findsOneWidget);
    expect(loggedIn, 0);

    await tester.enterText(field('aip-login-code'), gw.totp);
    await tester.tap(find.text('验证并登录'));
    await tester.pumpAndSettle();
    expect(loggedIn, 1);
    expect(session.isLoggedIn, isTrue);
  });

  testWidgets('API 密钥登录', (tester) async {
    const key = 'sk-claude-0123456789abcdef';
    gw.keyModels[key] = ['claude-opus-5-5'];
    await pumpLogin(tester);
    await tester.tap(find.text('API 密钥'));
    await tester.pumpAndSettle();
    expect(field('aip-login-email'), findsNothing);

    await tester.enterText(field('aip-login-key1'), key);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();

    expect(loggedIn, 1);
    expect(session.keyMode, isTrue);
    expect(session.keyFor(AipApp.claude), key);
  });

  testWidgets('API 密钥无效：显示说明，留在登录页', (tester) async {
    await pumpLogin(tester);
    await tester.tap(find.text('API 密钥'));
    await tester.pumpAndSettle();
    await tester.enterText(
      field('aip-login-key1'),
      'sk-unknown-0123456789abcdef',
    );
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();

    expect(find.text('API 密钥无效或已停用，请核对后重试。'), findsOneWidget);
    expect(loggedIn, 0);
    expect(session.isLoggedIn, isFalse);
  });

  testWidgets('可以再添加一把密钥（Claude、GPT 各一把）', (tester) async {
    const a = 'sk-claude-0123456789abcdef';
    const b = 'sk-openai-0123456789abcdef';
    gw.keyModels[a] = ['claude-opus-5-5'];
    gw.keyModels[b] = ['gpt-6.1-sol'];
    await pumpLogin(tester);
    await tester.tap(find.text('API 密钥'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('再添加一把'));
    await tester.pumpAndSettle();

    await tester.enterText(field('aip-login-key1'), a);
    await tester.enterText(field('aip-login-key2'), b);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();

    expect(loggedIn, 1);
    expect(session.keyFor(AipApp.claude), a);
    expect(session.keyFor(AipApp.gpt), b);
  });

  testWidgets('0.2.12：可以再加第三把密钥（Claude、GPT、Grok 各一把）', (tester) async {
    const a = 'sk-claude-0123456789abcdef';
    const b = 'sk-openai-0123456789abcdef';
    const c = 'sk-grok-0123456789abcdef';
    gw.keyModels[a] = ['claude-opus-5-5'];
    gw.keyModels[b] = ['gpt-6.1-sol'];
    gw.keyModels[c] = ['grok-4.7'];
    await pumpLogin(tester);
    await tester.tap(find.text('API 密钥'));
    await tester.pumpAndSettle();
    expect(field('aip-login-key3'), findsNothing);

    await tester.tap(find.textContaining('再添加一把'));
    await tester.pumpAndSettle();
    expect(field('aip-login-key2'), findsOneWidget);
    expect(field('aip-login-key3'), findsNothing);

    await tester.tap(find.textContaining('再添加一把'));
    await tester.pumpAndSettle();
    expect(field('aip-login-key3'), findsOneWidget);
    // 最多三把，按钮收起
    expect(find.textContaining('再添加一把'), findsNothing);

    await tester.enterText(field('aip-login-key1'), a);
    await tester.enterText(field('aip-login-key2'), b);
    await tester.enterText(field('aip-login-key3'), c);
    await tester.ensureVisible(find.text('登录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();

    expect(loggedIn, 1);
    expect(session.keyMode, isTrue);
    expect(session.keyFor(AipApp.claude), a);
    expect(session.keyFor(AipApp.gpt), b);
    expect(session.keyFor(AipApp.grok), c);
  });

  testWidgets('连不上平台时给出说明', (tester) async {
    gw.offline = true;
    await pumpLogin(tester);
    await tester.enterText(field('aip-login-email'), gw.email);
    await tester.enterText(field('aip-login-password'), gw.password);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();

    expect(find.text('无法连接平台，请检查网络后重试。'), findsOneWidget);
    expect(loggedIn, 0);
  });

  testWidgets('界面上没有上游项目的名字', (tester) async {
    await pumpLogin(tester);
    expect(find.textContaining('Kelivo'), findsNothing);
    await tester.tap(find.text('API 密钥'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Kelivo'), findsNothing);
  });

  testWidgets('0.2.15 粘贴密钥时页面已关闭：不更新界面、不抛异常', (tester) async {
    final pending = Completer<Object?>();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return pending.future;
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await pumpLogin(tester);
    await tester.tap(find.text('API 密钥'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('粘贴').first);
    await tester.pump();

    // 剪贴板结果还没回来，页面先关了
    await tester.pumpWidget(const SizedBox());
    pending.complete({'text': 'sk-claude-0123456789abcdef'});
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
