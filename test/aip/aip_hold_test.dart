// 0.1.10：
//   1. 回复结束后“起标题”的请求也让前台服务护着（最多 25 秒）——MobileBackgroundCoordinator.holdWhile；
//   2. 看到某个对话时撤掉它的完成通知——conversationShown；
//   3. 没起成的标题记成“临时”，下一轮成功后再起——AipProvisionalTitles。
import 'dart:async';

import 'package:Kelivo/aip/aip_background.dart';
import 'package:Kelivo/aip/aip_stall.dart';
import 'package:Kelivo/aip/aip_titles.dart';
import 'package:Kelivo/core/models/mobile_background_settings.dart';
import 'package:Kelivo/core/services/mobile_background.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('临时标题的记号', () {
    test('记下、认出、清掉；用户改过名就不算临时', () {
      var marks = AipProvisionalTitles.empty();
      expect(marks.isProvisional('c1', '帮我写周报'), isFalse);
      marks = marks.marked('c1', ' 帮我写周报 ');
      expect(marks.contains('c1'), isTrue);
      expect(marks.isProvisional('c1', '帮我写周报'), isTrue);
      // 用户自己改了名：记号还在，但不再算临时（调用方会清掉）
      expect(marks.isProvisional('c1', '周报（已改名）'), isFalse);
      marks = marks.cleared('c1');
      expect(marks.contains('c1'), isFalse);
      expect(marks.cleared('没记过的'), same(marks));
    });

    test('最多再试 3 次：试满之后记号自动去掉，标题就定成那个', () {
      var marks = AipProvisionalTitles.empty().marked('c1', '开头'); // 第一次兜底
      for (var retry = 1; retry < AipProvisionalTitles.maxRetries; retry++) {
        marks = marks.marked('c1', '开头');
        expect(
          marks.isProvisional('c1', '开头'),
          isTrue,
          reason: '第 $retry 次重试没成',
        );
      }
      marks = marks.marked('c1', '开头');
      expect(marks.contains('c1'), isFalse, reason: '试满了');
    });

    test('存取：编码再解码不变；坏数据当成空的', () {
      final marks = AipProvisionalTitles.empty()
          .marked('c1', '一')
          .marked('c2', '二')
          .marked('c2', '二');
      final again = AipProvisionalTitles.decode(marks.encode());
      expect(again.isProvisional('c1', '一'), isTrue);
      expect(again.isProvisional('c2', '二'), isTrue);
      expect(again.length, 2);
      // c2 已经重试过一次，再试两次就满
      expect(again.marked('c2', '二').marked('c2', '二').contains('c2'), isFalse);
      expect(AipProvisionalTitles.decode(null).isEmpty, isTrue);
      expect(AipProvisionalTitles.decode('不是 JSON').isEmpty, isTrue);
      expect(AipProvisionalTitles.decode('{"c":{"t":1}}').isEmpty, isTrue);
    });

    test('最多记 200 个对话，超出丢最早的', () {
      var marks = AipProvisionalTitles.empty();
      for (var i = 0; i < 205; i++) {
        marks = marks.marked('c$i', 't');
      }
      expect(marks.length, 200);
      expect(marks.contains('c0'), isFalse);
      expect(marks.contains('c204'), isTrue);
    });

    test('要不要问模型起标题：没名字或标题是临时的才问', () {
      bool needs(String? title, {bool provisional = false}) =>
          AipTitles.needsModelTitle(
            title: title,
            defaultTitle: '新对话',
            provisional: provisional,
          );
      expect(needs('新对话'), isTrue);
      expect(needs(''), isTrue);
      expect(needs('帮我写周报', provisional: true), isTrue);
      expect(needs('周报'), isFalse);
      // “重新生成”成功后：标题是临时的也起
      expect(
        AipTitles.shouldGenerateAfterReply(
          newMessageRound: false,
          scheduled: false,
          title: '帮我写周报',
          defaultTitle: '新对话',
          provisional: true,
        ),
        isTrue,
      );
    });
  });

  group('协调器', () {
    const channel = MethodChannel('test.aip_hold');
    final calls = <MethodCall>[];
    late AppLocalizations l10n;

    setUp(() async {
      calls.clear();
      l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return call.method == 'sync' || call.method == 'getStatus'
                ? <String, dynamic>{'notificationsAuthorized': true}
                : null;
          });
    });

    tearDown(() {
      AipStall.debugHeartbeatDisabled = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    MobileBackgroundCoordinator make() => MobileBackgroundCoordinator(
      channel: channel,
      platform: TargetPlatform.android,
    );

    Map<dynamic, dynamic> lastSync() =>
        calls.lastWhere((c) => c.method == 'sync').arguments as Map;
    int syncs() => calls.where((c) => c.method == 'sync').length;

    test('回复结束后起标题期间：任务没了但服务被留住；标题起完就放手', () async {
      final coordinator = make()..titleResolver = (_) => '帮我写周报';
      addTearDown(coordinator.dispose);
      await coordinator.configure(AipBackground.defaults, l10n);
      await coordinator.start(
        id: 'a',
        conversationId: 'c-a',
        title: '新对话',
        cancel: () async {},
      );
      final title = Completer<void>();
      // 顺序和真实流程一样：先登记“起标题”，再结束回复
      coordinator.holdWhile('title:c-a', title.future, conversationId: 'c-a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('a', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      var snap = lastSync();
      expect(snap['tasks'], isEmpty);
      expect(snap['hold'], {
        'conversationId': 'c-a',
        'title': '帮我写周报',
        'detail': '正在收尾…',
      });
      expect(coordinator.activeHoldKeys, {'title:c-a'});
      // 完成通知照常在回复结束时就发了，不等标题
      expect(calls.where((c) => c.method == 'showCompletion'), hasLength(1));

      title.complete();
      await Future<void>.delayed(Duration.zero);
      await coordinator.flush();
      snap = lastSync();
      expect(snap['hold'], isNull);
      expect(coordinator.activeHoldKeys, isEmpty);
    });

    test('起标题失败也一样放手', () async {
      final coordinator = make();
      addTearDown(coordinator.dispose);
      await coordinator.configure(AipBackground.defaults, l10n);
      final title = Completer<void>();
      coordinator.holdWhile('title:c', title.future, conversationId: 'c');
      await coordinator.flush();
      expect(lastSync()['hold'], isNotNull);
      title.completeError(StateError('boom'));
      await Future<void>.delayed(Duration.zero);
      await coordinator.flush();
      expect(lastSync()['hold'], isNull);
    });

    test('封顶 25 秒：标题一直不回来也不会把服务一直占着；期间心跳照常', () {
      fakeAsync((async) {
        final coordinator = make();
        coordinator.configure(AipBackground.defaults, l10n);
        async.flushMicrotasks();
        final never = Completer<void>();
        coordinator.holdWhile('title:c', never.future, conversationId: 'c');
        async.flushMicrotasks();
        expect(lastSync()['hold'], isNotNull);
        async.elapse(const Duration(seconds: 24));
        expect(coordinator.activeHoldKeys, isNotEmpty);
        async.elapse(const Duration(seconds: 2));
        expect(coordinator.activeHoldKeys, isEmpty);
        expect(lastSync()['hold'], isNull);
        // 放手之后不再有心跳
        final after = syncs();
        async.elapse(const Duration(minutes: 5));
        expect(syncs(), after);
        expect(AipBackground.titleHoldCap, const Duration(seconds: 25));
        coordinator.dispose();
      });
    });

    test('“后台继续回复”关着时不留服务', () async {
      final coordinator = make();
      addTearDown(coordinator.dispose);
      await coordinator.configure(const MobileBackgroundSettings(), l10n);
      final before = syncs();
      coordinator.holdWhile(
        'title:c',
        Completer<void>().future,
        conversationId: 'c',
      );
      await coordinator.flush();
      expect(coordinator.activeHoldKeys, isEmpty);
      expect(syncs(), before);
    });

    test('看到某个对话时撤掉它的完成通知：回到前台时、切换对话时；在后台时不撤', () async {
      final coordinator = make();
      addTearDown(coordinator.dispose);
      await coordinator.configure(AipBackground.defaults, l10n);
      List<Object?> cleared() => [
        for (final c in calls)
          if (c.method == 'clearCompletion') c.arguments,
      ];
      var visible = 'c-1';
      coordinator.visibleConversation = () => visible;

      // 在后台：界面上“当前对话”变了也不撤（用户并没有看到）
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      coordinator.conversationShown('c-1');
      await coordinator.flush();
      expect(cleared(), isEmpty);

      // 回到前台：撤掉正在看的那个
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await coordinator.flush();
      expect(cleared(), ['c-1']);

      // 界面反复通知“还是这个对话”：不重复撤
      coordinator.conversationShown('c-1');
      coordinator.conversationShown('c-1');
      await coordinator.flush();
      expect(cleared(), ['c-1']);

      // 切到另一个对话：撤那个的
      visible = 'c-2';
      coordinator.conversationShown('c-2');
      await coordinator.flush();
      expect(cleared(), ['c-1', 'c-2']);

      // 没有在看任何对话（在设置页等）：不撤
      coordinator.conversationShown(null);
      await coordinator.flush();
      expect(cleared(), ['c-1', 'c-2']);
      // 再回到 c-2：再撤一次（期间可能又来了新的完成通知）
      coordinator.conversationShown('c-2');
      await coordinator.flush();
      expect(cleared(), ['c-1', 'c-2', 'c-2']);
    });
  });
}
