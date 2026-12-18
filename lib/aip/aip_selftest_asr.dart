// 仅自检包使用（--dart-define=AIP_SELFTEST=true 才生效，正式包里这些代码不执行）：
// 语音输入在真机上的联调。走的就是输入栏上那几个按钮的同一条路（应用自己在自己的界面上
// “点”麦克风、“完成”、“取消”），录的是手机麦克风的真声音，连的是编译时指定的那台 mock 语音中转：
//   --dart-define=AIP_ASR_URL=ws://<电脑的局域网地址>:8797/aip-asr/v1/stream
//   --dart-define=AIP_ASR_TOKEN=sk-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa   （mock 认的假凭证）
// 这两项只在自检包里起作用；正式包里地址固定是 AipConfig.asrUrl，凭证是登录的那一份。
//
// 启动：adb shell am start -n <包名>/cc.claudegpt.aipilot.MainActivity --es aip_selftest bg:asr:<秒>
// 三段：
//   1. 点麦克风（第一次会弹系统的录音权限对话框，要有人点“允许”）→ 说 <秒> 秒 → 点“完成”：
//      文字应留在输入框里、没有发出去
//   2. 再点麦克风 → 说几秒 → 点“取消”：输入框应回到第 1 段结束时的样子
//   3. 先登记一条“正在回复”的后台任务（前台服务跑起来，第一次会弹通知权限对话框）→ 再点麦克风 →
//      说几秒 → 应用退到后台：语音输入应自己停掉、字留着，前台服务还在；任务结束后服务停
// 观察：adb logcat | grep AIP-SELFTEST（最后一行 BG PASS / BG FAIL）
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../core/providers/asr_provider.dart';
import '../core/providers/settings_provider.dart';
import '../core/services/mobile_background.dart';
import '../features/home/controllers/home_page_controller.dart';
import '../l10n/app_localizations.dart';
import 'aip_asr.dart';
import 'aip_bt_mic.dart';
import 'aip_config.dart';
import 'aip_selftest.dart';
import 'aip_session.dart';

abstract final class AipAsrSelfTest {
  static const MethodChannel _native = MethodChannel('aip/selftest');
  static int _pointer = 9000;

  static void _log(String m) => AipSelfTest.log('BG asr $m');

  static String _clip(String s) => s.length <= 48
      ? s
      : '${s.substring(0, 20)}…${s.substring(s.length - 20)}';

  static Element? _find(bool Function(Widget widget) test) {
    Element? found;
    void visit(Element element) {
      if (found != null) return;
      if (test(element.widget)) {
        found = element;
        return;
      }
      element.visitChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.visitChildren(visit);
    return found;
  }

  /// 应用自己在自己的界面上点一下（和手指点是同一条事件通路）。
  static Future<bool> _tap(
    String what,
    bool Function(Widget widget) test,
  ) async {
    final box = _find(test)?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) {
      _log('tap $what: NOT FOUND');
      return false;
    }
    final at = box.localToGlobal(box.size.center(Offset.zero));
    final id = ++_pointer;
    GestureBinding.instance.handlePointerEvent(
      PointerDownEvent(pointer: id, position: at),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    GestureBinding.instance.handlePointerEvent(
      PointerUpEvent(pointer: id, position: at),
    );
    _log('tap $what at ${at.dx.round()},${at.dy.round()}');
    return true;
  }

  static bool Function(Widget) _tooltip(String message) =>
      (w) => w is Tooltip && w.message == message;

  static String _inputText() {
    final w = _find((w) => w is EditableText)?.widget;
    return w is EditableText ? w.controller.text : '<没找到输入框>';
  }

  static Future<bool> _until(bool Function() condition, int seconds) async {
    final sw = Stopwatch()..start();
    while (!condition()) {
      if (sw.elapsed.inSeconds >= seconds) return false;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return true;
  }

  static Future<String> _permission() async {
    try {
      return (await Permission.microphone.status).name;
    } catch (e) {
      return 'unknown(${e.runtimeType})';
    }
  }

  static Future<void> run(
    HomePageController controller,
    BuildContext context,
    List<String> parts,
  ) async {
    final seconds = parts.length > 2 ? (int.tryParse(parts[2]) ?? 8) : 8;
    final settings = context.read<SettingsProvider>();
    final asr = context.read<AsrProvider>();
    final l10n = AppLocalizations.of(context)!;
    await settings.loaded;
    final endpoint = AipAsrSession.endpoint;
    _log(
      'start seconds=$seconds endpoint=${endpoint.scheme}://${endpoint.host}:${endpoint.port}${endpoint.path} '
      'debugCredential=${AipConfig.debugAsrCredential.isNotEmpty} '
      'loggedIn=${AipSession.instance.isLoggedIn} '
      'service=${settings.selectedAsrService.runtimeType} '
      'micPermission=${await _permission()}',
    );
    const bt = ChannelAipBtMicPlatform();
    _log(
      'bluetooth mic: switch=${AipVoiceSettings.instance.bluetoothMic} '
      'headsetConnected=${await bt.headsetConnected()} routed=${await bt.routed()}',
    );
    final failures = <String>[];
    void check(bool ok, String what) {
      _log('${ok ? 'ok  ' : 'BAD '} $what');
      if (!ok) failures.add(what);
    }

    var updates = 0;
    var last = '';
    void onChange() {
      final t = asr.transcript;
      if (t == last) return;
      last = t;
      updates++;
      // mock 吐的是它自己的固定句子，不是手机录到的内容
      _log('transcript #$updates len=${t.length} "${_clip(t)}"');
    }

    asr.addListener(onChange);
    final mic = _tooltip(l10n.chatInputBarVoiceInputTooltip);
    final cancel = _tooltip(l10n.chatInputBarVoiceCancelTooltip);
    bool done(Widget w) => w.key == const ValueKey('aip-voice-done');
    final messagesBefore = controller.messages.length;
    await Future<void>.delayed(const Duration(seconds: 3));

    Future<bool> startListening(int wait) async {
      if (!await _tap('mic', mic)) return false;
      final ok = await _until(() => asr.isListening || asr.error != null, wait);
      final error = asr.errorObject;
      _log(
        'after mic: state=${asr.state.name} micPermission=${await _permission()} '
        'error=${error is AipAsrException ? '${error.code} ${error.message}' : asr.error}',
      );
      return ok && asr.isListening;
    }

    try {
      // 1. 说完：文字留在输入框，不发送
      check(_find(mic) != null, '输入栏上有麦克风按钮');
      // 第一次会弹录音权限对话框：留足时间等人（或外面的脚本）点“允许”
      final listening = await startListening(45);
      check(listening, '点麦克风后进入录音（拿到录音权限、连上语音中转）');
      if (!listening) return;
      check(_find(done) != null, '录音时有“完成”按钮');
      check(_find(cancel) != null, '录音时有“取消”按钮');
      for (var i = 0; i < seconds; i += 2) {
        await Future<void>.delayed(const Duration(seconds: 2));
        _log(
          't=${i + 2}s state=${asr.state.name} updates=$updates '
          'inputLen=${_inputText().length}',
        );
      }
      final during = _inputText();
      check(updates >= 2, '边说边出字（文字更新了 $updates 次）');
      check(during.isNotEmpty, '说话过程中字已经写进输入框');
      await _tap('done', done);
      await _until(() => !asr.isActive, 15);
      await Future<void>.delayed(const Duration(seconds: 1));
      final first = _inputText();
      _log('after done: state=${asr.state.name} input="${_clip(first)}"');
      check(!asr.isActive, '点“完成”后退出录音');
      check(first.isNotEmpty, '文字留在输入框里（${first.length} 个字）');
      check(
        first.startsWith(during) || during.startsWith(first),
        '定稿的文字接着说话时看到的，没有乱',
      );
      check(controller.messages.length == messagesBefore, '没有自动发出去');
      check(asr.error == null, '没有报错');

      // 2. 取消：回到开始说之前的样子
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!await startListening(15)) {
        check(false, '第二次点麦克风进入录音（这次不该再问权限）');
        return;
      }
      await Future<void>.delayed(const Duration(seconds: 4));
      final second = _inputText();
      check(
        second.length > first.length && second.startsWith(first),
        '第二次说的字接在原有文字后面（${first.length} → ${second.length}）',
      );
      await _tap('cancel', cancel);
      await _until(() => !asr.isActive, 10);
      await Future<void>.delayed(const Duration(seconds: 1));
      check(_inputText() == first, '点“取消”后输入框回到第二次开始说之前的样子');

      // 3. 别的对话正在回复（前台服务在跑）的时候说话，然后退到后台：
      //    录音不受前台服务影响；退到后台后语音输入自己停掉，前台服务照常留着，那条回复结束后才停
      await Future<void>.delayed(const Duration(seconds: 2));
      final coordinator = MobileBackgroundCoordinator.instance;
      const task = 'selftest-asr-task';
      await coordinator.start(
        id: task,
        conversationId: 'selftest-asr-conversation',
        title: '语音联调时正在回复的对话',
        cancel: () async {},
      );
      // 这里第一次会弹“通知权限”的系统对话框：等人（或外面的脚本）点完再开始说
      await Future<void>.delayed(const Duration(seconds: 16));
      Future<String> background() async {
        await coordinator.refreshStatus();
        final status = coordinator.status;
        bool? wake;
        try {
          wake = await _native.invokeMethod<bool>('wakeLockHeld');
        } catch (_) {}
        return 'tasks=${status.text('activeTasks')} '
            'fgs=${status.flag('foregroundServiceActive')} wake=$wake '
            'notifications=${status.flag('notificationsAuthorized')}';
      }

      _log('reply task running (foreground): ${await background()}');
      if (!await startListening(15)) {
        check(false, '第三次点麦克风进入录音（另一个对话正在回复）');
        return;
      }
      final updatesAt = updates;
      await Future<void>.delayed(const Duration(seconds: 4));
      _log('recording while reply task runs: ${await background()}');
      check(
        asr.isListening && updates > updatesAt + 5,
        '另一个对话正在回复时照常录音、出字（这 4 秒文字更新了 ${updates - updatesAt} 次）',
      );
      final third = _inputText();
      bool? back;
      try {
        back = await _native.invokeMethod<bool>('toBack');
      } catch (e) {
        _log('toBack FAILED ${e.runtimeType}');
      }
      _log('moved to background=$back');
      final stopped = await _until(() => !asr.isActive, 10);
      await Future<void>.delayed(const Duration(seconds: 2));
      final kept = _inputText();
      final inBackground = await background();
      _log(
        'in background: state=${asr.state.name} $inBackground '
        'input="${_clip(kept)}"',
      );
      check(stopped, '退到后台后语音输入自己停掉（不在后台继续录音）');
      check(
        kept.length >= third.length && kept.startsWith(first),
        '退到后台时已经出来的字留着（${third.length} → ${kept.length}）',
      );
      check(
        coordinator.status.flag('foregroundServiceActive'),
        '退到后台后前台服务还在（那条回复照常继续，没有被语音输入带停）',
      );
      await coordinator.finish(task, BackgroundTaskOutcome.completed);
      await Future<void>.delayed(const Duration(seconds: 3));
      final after = await background();
      _log('reply task finished: $after');
      check(
        !coordinator.status.flag('foregroundServiceActive'),
        '那条回复结束后前台服务停',
      );
      check(controller.messages.length == messagesBefore, '全程没有发出任何消息');
    } catch (e, st) {
      _log('EXCEPTION ${e.runtimeType} $e');
      _log('$st'.split('\n').take(6).join(' | '));
      failures.add('exception');
    } finally {
      asr.removeListener(onChange);
      _log('result failures=${failures.length} ${failures.join('；')}');
      AipSelfTest.log(failures.isEmpty ? 'BG PASS' : 'BG FAIL');
    }
  }
}
