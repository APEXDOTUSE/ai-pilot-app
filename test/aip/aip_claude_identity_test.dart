// 0.2.7/0.2.8：设置里的“Claude Code 模拟”开关（lib/aip/aip_claude_identity.dart）。
// 默认开；关掉会记住；设置页里的开关点一下就能切换，没有副标题。
// device_id 持久保存；session_id 按聊天会话生成（同一会话内不变、新对话换新、重启重新生成）。
import 'package:Kelivo/aip/aip_claude_identity.dart';
import 'package:Kelivo/aip/pages/aip_claude_identity_section.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/business_test_harness.dart';

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('开关默认开；关掉会记住', () async {
    SharedPreferences.setMockInitialValues({});
    final identity = AipClaudeIdentity.instance..debugReset();
    addTearDown(identity.debugReset);
    await identity.load();
    expect(identity.enabled, isTrue);

    var changed = 0;
    void listener() => changed++;
    identity.addListener(listener);
    addTearDown(() => identity.removeListener(listener));

    await identity.setEnabled(false);
    expect(identity.enabled, isFalse);
    expect(changed, 1);

    // 重新启动：读回来还是关
    identity.debugReset();
    expect(identity.enabled, isTrue);
    await identity.load();
    expect(identity.enabled, isFalse);

    await identity.setEnabled(true);
    expect(identity.enabled, isTrue);
  });

  test('device_id 随机生成、保存在本机，重启后不变', () async {
    SharedPreferences.setMockInitialValues({});
    final identity = AipClaudeIdentity.instance..debugReset();
    addTearDown(identity.debugReset);
    await identity.load();

    final device = identity.deviceId;
    expect(device, matches(RegExp(r'^[0-9a-f]{64}$')));

    // 已存进本机
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('aip_claude_identity_device_id'), device);

    // 重新启动：读回来还是同一个
    identity.debugReset();
    await identity.load();
    expect(identity.deviceId, device);
  });

  test('session_id 按会话生成：同一会话内不变，新对话换新，重启重新生成，不落盘', () async {
    SharedPreferences.setMockInitialValues({});
    final identity = AipClaudeIdentity.instance..debugReset();
    addTearDown(identity.debugReset);
    await identity.load();

    final a = identity.sessionIdFor('conversation-a');
    final b = identity.sessionIdFor('conversation-b');
    expect(a, matches(_uuid));
    expect(b, matches(_uuid));
    expect(a, isNot(b));
    // 同一会话内续写：还是同一个
    expect(identity.sessionIdFor('conversation-a'), a);
    expect(identity.sessionIdFor('conversation-b'), b);
    // 空/没有会话 id：按进程一个，也稳定
    final fallback = identity.sessionIdFor(null);
    expect(fallback, matches(_uuid));
    expect(identity.sessionIdFor(''), fallback);
    expect(identity.sessionIdFor(null), fallback);
    expect([a, b], isNot(contains(fallback)));

    // 不持久化 session_id（旧版本留下的键也不会再读）
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('aip_claude_identity_session_id'), isNull);

    // 重启（模拟进程重启）：会话 id 全部换新，device_id 不变
    final device = identity.deviceId;
    identity.debugReset();
    await identity.load();
    expect(identity.deviceId, device);
    final a2 = identity.sessionIdFor('conversation-a');
    expect(a2, matches(_uuid));
    expect(a2, isNot(a));
    expect(identity.sessionIdFor('conversation-b'), isNot(b));
    expect(identity.sessionIdFor(null), isNot(fallback));
  });

  test('load() 并发调用共用同一次读取，等它完成就能读到保存的开关', () async {
    SharedPreferences.setMockInitialValues({'aip_claude_identity': false});
    final identity = AipClaudeIdentity.instance..debugReset();
    addTearDown(identity.debugReset);
    await Future.wait([identity.load(), identity.load(), identity.load()]);
    expect(identity.enabled, isFalse);
  });

  testWidgets('设置里的开关：标题“Claude Code 模拟”、没有副标题，默认开着，点一下关掉、再点打开', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final identity = AipClaudeIdentity.instance..debugReset();
    addTearDown(identity.debugReset);
    // 0.2.10：这一块多了“显示思考过程”开关（读 SettingsProvider），测试里给一个
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: const MaterialApp(
          home: Scaffold(body: AipClaudeIdentitySection()),
        ),
      ),
    );
    expect(find.text('Claude Code 模拟'), findsOneWidget);
    expect(find.textContaining('Claude Code 身份'), findsNothing);
    expect(find.textContaining('部分分组要求'), findsNothing);
    final tile = find.ancestor(
      of: find.text('Claude Code 模拟'),
      matching: find.byType(SwitchListTile),
    );
    expect(tile, findsOneWidget);
    expect(tester.widget<SwitchListTile>(tile).subtitle, isNull);
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);

    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(identity.enabled, isFalse);
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);

    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(identity.enabled, isTrue);
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);
  });
}
