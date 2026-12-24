import 'package:Kelivo/aip/aip_claude_identity.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/aip/pages/aip_group_section.dart';
import 'package:Kelivo/shared/widgets/snackbar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_gateway.dart';

void main() {
  late FakeGateway gw;
  late MemoryAipSecureStore store;
  late AipSession session;

  AipSession newSession() => AipSession(
    store: store,
    api: GatewayApi(client: gw.client()),
    deviceModel: () async => 'Pixel 9',
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AipClaudeIdentity.instance.debugReset();
    gw = FakeGateway();
    gw.groups.add({
      'id': 3,
      'name': 'Claude-2',
      'platform': 'anthropic',
      'status': 'active',
    });
    store = MemoryAipSecureStore();
    session = newSession();
  });

  Future<void> pumpSection(WidgetTester tester) async {
    AipSession.instance = session;
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: AipGroupSection())),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('显示 Claude、GPT 各自当前的分组；只有一个可选分组的不提供切换', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpSection(tester);

    expect(find.text('Claude'), findsOneWidget);
    expect(find.text('Claude-1'), findsOneWidget);
    expect(find.text('GPT'), findsOneWidget);
    expect(find.text('GPT-1'), findsOneWidget);
    // 只有 Claude 有多个可选分组：只有它带箭头、能点
    expect(find.byIcon(LucideIcons.chevronRight), findsOneWidget);

    // 点 GPT：没有可选清单
    await tester.tap(find.text('GPT'));
    await tester.pumpAndSettle();
    expect(find.text('选择 GPT 分组'), findsNothing);
  });

  testWidgets('切换 Claude 分组：弹出可选清单，选定后移动密钥并显示新分组', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpSection(tester);
    final key = session.keyFor(AipApp.claude);

    await tester.tap(find.text('Claude-1'));
    await tester.pumpAndSettle();
    expect(find.text('选择 Claude 分组'), findsOneWidget);
    expect(find.text('Claude-2'), findsOneWidget);

    await tester.tap(find.text('Claude-2'));
    await tester.pumpAndSettle();

    expect(find.text('选择 Claude 分组'), findsNothing);
    expect(find.text('Claude-2'), findsOneWidget);
    expect(find.text('Claude-1'), findsNothing);
    expect(
      AppSnackBarManager().activeToasts.map((e) => e.notification.message),
      contains('已切换到 Claude-2'),
    );
    expect(session.keyFor(AipApp.claude), key);
    expect(
      gw.keys.firstWhere((k) => k['id'] == session.data!.keyIds[AipApp.claude])['group_id'],
      3,
    );
    // GPT 不受影响
    expect(find.text('GPT-1'), findsOneWidget);
    // 等提示消失，免得残留计时器
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('切换失败：提示原因，分组不变', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpSection(tester);
    gw.rejectKeyUpdate = true;
    gw.rejectKeyCreate = true;

    await tester.tap(find.text('Claude-1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Claude-2'));
    await tester.pumpAndSettle();

    expect(
      AppSnackBarManager().activeToasts.map((e) => e.notification.message),
      contains('平台暂时无法处理请求（HTTP 500），请稍后重试。'),
    );
    expect(find.text('Claude-1'), findsOneWidget);
    expect(session.data!.groupIds[AipApp.claude], 1);
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('切换成功但随后刷新分组失败：仍显示新分组，并提示“刷新失败，点此重试”', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpSection(tester);
    gw.rejectGroupList = true;

    await tester.tap(find.text('Claude-1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Claude-2'));
    await tester.pumpAndSettle();

    expect(find.text('Claude-2'), findsOneWidget, reason: '刷新失败也显示新选的分组');
    expect(find.text('Claude-1'), findsNothing);
    expect(find.text('刷新失败，点此重试'), findsOneWidget);
    // 恢复后点重试
    gw.rejectGroupList = false;
    await tester.tap(find.text('刷新失败，点此重试'));
    await tester.pumpAndSettle();
    expect(find.text('刷新失败，点此重试'), findsNothing);
    expect(find.text('Claude-2'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('底部清单快速双击同一项：只关一次清单，设置页还在', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpSection(tester);

    await tester.tap(find.text('Claude-1'));
    await tester.pumpAndSettle();
    final item = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text('Claude-2'),
    );
    expect(item, findsOneWidget);
    await tester.tap(item);
    await tester.pump();
    // 清单还没完全关掉时又点了一下同一项
    if (item.evaluate().isNotEmpty) {
      await tester.tap(item.first, warnIfMissed: false);
    }
    await tester.pumpAndSettle();

    expect(find.byType(AipGroupSection), findsOneWidget, reason: '设置页没有被多关一层');
    expect(find.text('Claude-2'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('当前分组不可用：显示“未选择（当前分组不可用）”，只剩一个分组也能点回来', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    // 平台把 Claude-1 下线，只剩 Claude-2
    gw.groups.removeWhere((g) => g['id'] == 1);
    await pumpSection(tester);

    expect(find.text('未选择（当前分组不可用）'), findsOneWidget);
    expect(find.byIcon(LucideIcons.chevronRight), findsOneWidget);

    await tester.tap(find.text('未选择（当前分组不可用）'));
    await tester.pumpAndSettle();
    expect(find.text('选择 Claude 分组'), findsOneWidget);
    await tester.tap(find.text('Claude-2'));
    await tester.pumpAndSettle();

    expect(find.text('Claude-2'), findsOneWidget);
    expect(find.text('未选择（当前分组不可用）'), findsNothing);
    // 现在就在唯一的可选分组里，不用再切
    expect(find.byIcon(LucideIcons.chevronRight), findsNothing);
    expect(session.data!.groupIds[AipApp.claude], 3);
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('API 密钥登录：不显示分组', (tester) async {
    final key = gw.addKey('my key', 1);
    await tester.runAsync(() => session.loginWithKeys([key]));
    await pumpSection(tester);

    expect(find.byType(ListTile), findsNothing);
  });

  testWidgets('0.2.12：有 Grok 分组时多显示 Grok 一行，只有一个可选分组不带箭头', (tester) async {
    gw.addGrokGroup();
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpSection(tester);

    expect(find.text('Claude'), findsOneWidget);
    expect(find.text('GPT'), findsOneWidget);
    expect(find.text('Grok'), findsOneWidget);
    expect(find.text('Grok-1'), findsOneWidget);
    expect(session.keyFor(AipApp.grok), isNotEmpty);
    // 只有 Claude 有多个可选分组：仍然只有它带箭头
    expect(find.byIcon(LucideIcons.chevronRight), findsOneWidget);
  });

  testWidgets('0.2.9：带 claude_code_only 的分组能选，清单里标注“需开启 Claude Code 模拟”', (tester) async {
    gw.groups.add({
      'id': 4,
      'name': 'Claude-100',
      'platform': 'anthropic',
      'status': 'active',
      'claude_code_only': true,
    });
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpSection(tester);

    await tester.tap(find.text('Claude-1'));
    await tester.pumpAndSettle();
    expect(find.text('Claude-100'), findsOneWidget);
    expect(find.text('需开启 Claude Code 模拟'), findsOneWidget);

    await tester.tap(find.text('Claude-100'));
    await tester.pumpAndSettle();
    expect(find.text('Claude-100'), findsOneWidget);
    expect(session.data!.groupIds[AipApp.claude], 4);
    expect(
      AppSnackBarManager().activeToasts.map((e) => e.notification.message),
      contains('已切换到 Claude-100'),
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('0.2.9：当前是带 claude_code_only 的分组、但“Claude Code 模拟”关着时给出提示；选这类分组时也提醒', (tester) async {
    gw.groups.add({
      'id': 4,
      'name': 'Claude-100',
      'platform': 'anthropic',
      'status': 'active',
      'claude_code_only': true,
    });
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpSection(tester);
    // 默认开着模拟：没有提示
    expect(find.byKey(const ValueKey('aip-group-needs-sim')), findsNothing);

    // 关掉模拟后切到 Claude-100：成功，但提示要打开模拟
    await tester.runAsync(() => AipClaudeIdentity.instance.setEnabled(false));
    await tester.tap(find.text('Claude-1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Claude-100'));
    await tester.pumpAndSettle();
    expect(session.data!.groupIds[AipApp.claude], 4);
    expect(
      AppSnackBarManager().activeToasts.map((e) => e.notification.message),
      contains('已切换到 Claude-100；请打开“Claude Code 模拟”才能用'),
    );
    // 分组行下面有常驻提示
    final hint = find.byKey(const ValueKey('aip-group-needs-sim'));
    expect(hint, findsOneWidget);
    expect(
      find.textContaining('当前分组“Claude-100”需开启 Claude Code 模拟才能用'),
      findsOneWidget,
    );

    // 打开模拟：提示消失
    await tester.runAsync(() => AipClaudeIdentity.instance.setEnabled(true));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('aip-group-needs-sim')), findsNothing);
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('0.2.15 选择分组的清单还开着时设置页已经卸载：选定后不再更新界面、不抛异常', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    AipSession.instance = session;
    final show = ValueNotifier<bool>(true);
    addTearDown(show.dispose);
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ValueListenableBuilder<bool>(
        valueListenable: show,
        builder: (_, visible, _) => MaterialApp(
          navigatorKey: navKey,
          home: Scaffold(
            body: visible
                ? const SingleChildScrollView(child: AipGroupSection())
                : const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Claude-1'));
    await tester.pumpAndSettle();
    expect(find.text('选择 Claude 分组'), findsOneWidget);

    // 分组块从页面上卸掉（清单还在导航器里）
    show.value = false;
    await tester.pump();
    expect(find.byType(AipGroupSection), findsNothing);

    // 在清单里选一个：清单关闭，之前 await 的代码继续往下走
    await tester.tap(find.text('Claude-2'));
    await tester.pumpAndSettle();
    expect(find.text('选择 Claude 分组'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
