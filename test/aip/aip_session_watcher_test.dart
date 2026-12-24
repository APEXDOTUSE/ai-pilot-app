// 0.2.15：登录失效提示（AipSessionWatcher）。
// 以前弹一次之后点“稍后”就不再复位，同一次运行里后面的请求再失败也不会提示。
// 现在：同一批失败只弹一次；点“稍后”之后又有新的请求失败（序号变了）会再弹；
// 重新登录成功后不再算失效。
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/aip/pages/aip_account_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_gateway.dart';

void main() {
  late FakeGateway gw;
  late MemoryAipSecureStore store;
  late AipSession session;
  AipSession? previous;

  setUp(() {
    gw = FakeGateway();
    store = MemoryAipSecureStore();
    session = AipSession(
      store: store,
      api: GatewayApi(client: gw.client()),
      deviceModel: () async => 'Pixel 9',
    );
    previous = AipSession.instance;
    AipSession.instance = session;
  });

  tearDown(() {
    if (previous != null) AipSession.instance = previous!;
  });

  Future<void> pumpWatcher(WidgetTester tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: key,
        home: AipSessionWatcher(
          navigatorKey: key,
          child: const Scaffold(body: Text('主界面')),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> failCall(WidgetTester tester) async {
    await tester.runAsync(() async {
      await expectLater(
        session.call('GET', '/user/profile'),
        throwsA(isA<ApiError>()),
      );
    });
    await tester.pumpAndSettle();
  }

  testWidgets('0.2.15 点“稍后”之后又有新的请求失败会再提示一次；同一批失败只弹一个', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpWatcher(tester);
    expect(find.text('需要重新登录'), findsNothing);

    gw.validAccess.clear();
    gw.refreshRejectReason = 'TOKEN_REVOKED';
    await failCall(tester);
    expect(find.text('需要重新登录'), findsOneWidget);
    expect(find.text(session.sessionLostText), findsOneWidget);

    // 弹窗还开着时又来一次失败：不叠第二个弹窗
    await failCall(tester);
    expect(find.text('需要重新登录'), findsOneWidget);

    // 点“稍后”：弹窗关掉，界面还能继续用
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
    expect(find.text('需要重新登录'), findsNothing);
    expect(find.text('主界面'), findsOneWidget);

    // 之后又一次请求失败：重新提示
    await failCall(tester);
    expect(find.text('需要重新登录'), findsOneWidget);
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
    expect(find.text('需要重新登录'), findsNothing);
  });

  testWidgets('0.2.15 重新登录之后又失效：照样提示', (tester) async {
    await tester.runAsync(() => session.login(gw.email, gw.password));
    await pumpWatcher(tester);
    gw.validAccess.clear();
    gw.refreshRejectReason = 'TOKEN_REVOKED';
    await failCall(tester);
    expect(find.text('需要重新登录'), findsOneWidget);
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();

    // 重新登录成功
    await tester.runAsync(() async {
      gw.refreshRejectReason = null;
      await session.login(gw.email, gw.password);
    });
    await tester.pumpAndSettle();
    expect(session.sessionLost, isFalse);

    // 再次失效：新的序号，再次提示
    gw.validAccess.clear();
    gw.refreshRejectReason = 'TOKEN_REVOKED';
    await failCall(tester);
    expect(find.text('需要重新登录'), findsOneWidget);
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
  });
}
