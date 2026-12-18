// 切到后台后回复继续跑（0.1.8）：AI Pilot 这边加的规则。
// 机制本身（前台服务、任务快照、取消、被打断）是上游的，上游的用例在
// test/core/services/mobile_background_test.dart 和 android 的 BackgroundRuntimeTest。
import 'dart:convert';

import 'package:Kelivo/aip/aip_background.dart';
import 'package:Kelivo/core/models/mobile_background_settings.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/mobile_background.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/business_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('默认设置', () {
    test('新装：后台继续回复和完成通知默认都开，其余可选项默认关', () async {
      final settings = SettingsProvider(
        (await createBusinessTestHarness()).preferences,
      );
      addTearDown(settings.dispose);
      await settings.loaded;
      final bg = settings.mobileBackground;
      expect(bg.androidEnabled, isTrue);
      expect(bg.notificationsEnabled, isTrue);
      expect(bg.overlayEnabled, isFalse);
      expect(bg.liveUpdatesEnabled, isFalse);
      expect(bg.privacyMode, isFalse);
    });

    test('从旧版本升级：存过“关”的也替用户打开一次，之后用户再关就照用户的', () async {
      final prefs = (await createBusinessTestHarness()).preferences;
      // 旧版本里动过这一页别的开关，于是存下了一份“后台继续回复 = 关”的设置
      await prefs.setString(
        'mobile_background_settings_v1',
        jsonEncode(const MobileBackgroundSettings(privacyMode: true).toJson()),
      );
      final first = SettingsProvider(prefs);
      await first.loaded;
      expect(first.mobileBackground.androidEnabled, isTrue);
      expect(first.mobileBackground.notificationsEnabled, isTrue);
      // 用户原来的其他选择不动
      expect(first.mobileBackground.privacyMode, isTrue);

      // 用户自己关掉
      await first.setMobileBackground(
        first.mobileBackground.copyWith(androidEnabled: false),
      );
      first.dispose();

      final second = SettingsProvider(prefs);
      addTearDown(second.dispose);
      await second.loaded;
      expect(second.mobileBackground.androidEnabled, isFalse);
      expect(second.mobileBackground.notificationsEnabled, isTrue);
    });
  });

  group('规则', () {
    test('完成通知：普通对话只在应用不在前台时发', () {
      bool notify({required bool fg, bool viewing = false}) =>
          AipBackground.shouldNotifyCompletion(
            foreground: fg,
            scheduled: false,
            viewingThisConversation: viewing,
          );
      expect(notify(fg: false), isTrue);
      expect(notify(fg: false, viewing: true), isTrue);
      // 人在应用里：正看着这个会话不发，在看别的会话也不发
      expect(notify(fg: true, viewing: true), isFalse);
      expect(notify(fg: true), isFalse);
    });

    test('通知权限：只在前台、还没权限、功能开着时才去问', () {
      bool ask({
        bool fg = true,
        bool authorized = false,
        MobileBackgroundSettings s = AipBackground.defaults,
      }) => AipBackground.shouldAskNotifications(
        foreground: fg,
        settings: s,
        notificationsAuthorized: authorized,
      );
      expect(ask(), isTrue);
      expect(ask(fg: false), isFalse);
      expect(ask(authorized: true), isFalse);
      expect(ask(s: const MobileBackgroundSettings()), isFalse);
      // 只开其中一项也要问：常驻通知和完成通知都靠这个权限显示
      expect(
        ask(s: const MobileBackgroundSettings(androidEnabled: true)),
        isTrue,
      );
    });

    test('多个会话同时在回复时的通知标题', () {
      expect(AipBackground.multiTitle(2), '2 个对话正在回复');
    });
  });

  group('协调器', () {
    const channel = MethodChannel('test.aip_background');
    final calls = <MethodCall>[];
    final notifications = <Map<String, String?>>[];
    late MobileBackgroundCoordinator coordinator;
    late AppLocalizations l10n;
    var authorized = false;

    setUp(() async {
      calls.clear();
      notifications.clear();
      authorized = false;
      l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            if (call.method == 'sync' || call.method == 'getStatus') {
              return <String, dynamic>{'notificationsAuthorized': authorized};
            }
            if (call.method == 'requestNotificationsOnce') return true;
            return null;
          });
      coordinator = MobileBackgroundCoordinator(
        channel: channel,
        platform: TargetPlatform.android,
        notificationSender: ({required conversationId, title, body}) async {
          notifications.add({
            'id': conversationId,
            'title': title,
            'body': body,
          });
        },
      );
      await coordinator.configure(AipBackground.defaults, l10n);
    });

    tearDown(() async {
      await coordinator.flush();
      coordinator.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    Future<void> start(String id, {String title = '周报怎么写'}) =>
        coordinator.start(
          id: id,
          conversationId: 'c-$id',
          title: title,
          cancel: () async {},
        );

    List<Map<dynamic, dynamic>> snapshots() => [
      for (final c in calls)
        if (c.method == 'sync') c.arguments as Map<dynamic, dynamic>,
    ];

    int asked() =>
        calls.where((c) => c.method == 'requestNotificationsOnce').length;

    test('在前台开始生成、还没有通知权限：去问一次权限；任务照常交给前台服务', () async {
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await start('a');
      await coordinator.flush();
      expect(asked(), 1);
      final snap = snapshots().last;
      expect((snap['settings'] as Map)['androidEnabled'], isTrue);
      expect(snap['tasks'], hasLength(1));
      // 拒绝了也一样：每次开始生成，任务都交给原生侧（前台服务不看通知权限）
      await coordinator.finish('a', BackgroundTaskOutcome.completed);
      await start('b');
      await coordinator.flush();
      expect(snapshots().last['tasks'], hasLength(1));
    });

    test('已经有通知权限：不问', () async {
      authorized = true;
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await start('a');
      await coordinator.flush();
      expect(asked(), 0);
    });

    test('应用不在前台时开始的任务（比如重试）：不弹权限对话框', () async {
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await start('a');
      await coordinator.flush();
      expect(asked(), 0);
    });

    test('回复完成时应用在后台：发完成通知，标题是会话标题', () async {
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await start('a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('a', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(notifications, hasLength(1));
      expect(notifications.single['id'], 'c-a');
      expect(notifications.single['title'], '周报怎么写');
      expect(notifications.single['body'], '回复已完成');
    });

    test('回复完成时人在应用里：不发通知（哪怕在看别的会话）', () async {
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      coordinator.visibleConversation = () => 'another';
      await start('a');
      await coordinator.finish('a', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(notifications, isEmpty);
    });

    test('切到后台又回来之后才完成：不发通知', () async {
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await start('a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      coordinator.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await coordinator.finish('a', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(notifications, isEmpty);
    });

    test('用户点了停止：不发完成通知', () async {
      await start('a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('a', BackgroundTaskOutcome.cancelled);
      await coordinator.flush();
      expect(notifications, isEmpty);
    });

    test('在后台失败：也通知，让用户知道回来看', () async {
      await start('a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('a', BackgroundTaskOutcome.failed);
      await coordinator.flush();
      expect(notifications.single['body'], contains('失败'));
    });

    test('完成通知的开关关了：不发', () async {
      await coordinator.configure(
        AipBackground.defaults.copyWith(notificationsEnabled: false),
        l10n,
      );
      await start('a');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('a', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(notifications, isEmpty);
    });

    test('两个会话同时生成：两个任务都在快照里，各自结束各自通知', () async {
      await start('a', title: '会话甲');
      await start('b', title: '会话乙');
      await coordinator.flush();
      final snap = snapshots().last;
      expect(snap['tasks'], hasLength(2));
      expect((snap['labels'] as Map)['multi'], '2 个对话正在回复');
      coordinator.didChangeAppLifecycleState(AppLifecycleState.paused);
      await coordinator.finish('a', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(snapshots().last['tasks'], hasLength(1));
      await coordinator.finish('b', BackgroundTaskOutcome.completed);
      await coordinator.flush();
      expect(snapshots().last['tasks'], isEmpty);
      expect(notifications.map((n) => n['title']), ['会话甲', '会话乙']);
    });

    test('在通知上点“停止”：原生侧回调取消，对应会话的取消函数被调用', () async {
      var cancelled = 0;
      await coordinator.start(
        id: 'a',
        conversationId: 'c-a',
        title: '会话甲',
        cancel: () async => cancelled++,
      );
      await coordinator.flush();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('cancelTasks', {
                'ids': ['a'],
                'reason': null,
              }),
            ),
            (_) {},
          );
      await coordinator.flush();
      expect(cancelled, 1);
    });

    test('通知里的名字是 AI Pilot 的，没有上游的名字', () async {
      await start('a', title: '');
      await coordinator.flush();
      final snap = snapshots().last;
      final text = jsonEncode(snap);
      expect(text.contains('Kelivo'), isFalse);
      expect((snap['labels'] as Map)['app'], 'AI Pilot');
      expect((snap['labels'] as Map)['channel'], contains('正在回复'));
      // 会话还没有标题时用应用名
      expect((snap['tasks'] as List).single['title'], contains('AI Pilot'));
    });
  });
}
