// 仅自检包使用（--dart-define=AIP_SELFTEST=true 才生效，正式包里这些代码不执行）：
// “切到后台后回复照样跑完”这一套在真机上的自检。不需要人操作、不连任何服务器：
// 进程里起一个只听本机回环的假网关（回复每秒吐一小段），进到主界面后自动发消息，
// 几秒后应用自己退到后台，然后按模式检查结果，最后打 PASS / FAIL。
//
// 跑哪一种由启动参数决定（不用重新打包）：
//   adb shell am start -n <包名>/cc.claudegpt.aipilot.MainActivity --es aip_selftest <模式>
//     bg:fgs:<秒>            后台继续回复开着（默认设置）：回复应完整跑完
//     bg:nofgs:<秒>          关掉（0.1.7 及以前的行为），对照用
//     bg:stop:<秒>           生成途中在后台“点停止”（给前台服务发 STOP，和通知上的按钮同一条路）：
//                            回复应停在一半、内容保留、服务停、唤醒锁放
//     bg:multi:<秒>          两个会话同时生成：两条都应完整，期间任务数到过 2，结束后服务停
//     bg:stall:<秒>:<超时秒>  假网关吐 5 段后不再发数据（连接不断）：超时后这条回复应判失败，
//                            服务停、唤醒锁放。<超时秒> 不写就用正式的超时（Claude 3 分钟）
//     bg:watchdog:<秒>:<秒数> 同上，但关掉 Dart 的心跳和超时，只留原生看门狗：到点后原生侧自己停服务
//     bg:title:<秒>:<延迟秒>  回复结束后，假网关对“起标题”的请求拖 <延迟秒> 才回答：这段时间里
//                            前台服务和唤醒锁应当还在；标题应是模型起的那个；起完后服务停
//     bg:twice:<秒>          同一个对话在后台先后完成两次：两次都应各发一条会响的完成通知
//                            （看系统日志里 notification_enqueue 的 flags：0x10 会响，0x18 是只换标题不响）
//     bg:busy:<秒>:<次数>    假网关对前 <次数> 次对话请求回“过载”（HTTP 200 之后流里的一行 overloaded_error）：
//                            2 次 → App 应等 3 秒、10 秒各重试一次，第三次答出来，回复完整；
//                            3 次 → 重试 2 次后失败，气泡里是人话 + 可展开的详情，不出现 App 自己拼的前缀
//     bg:asr:<秒>            语音输入联调（连编译时指定的局域网 mock，见 aip_selftest_asr.dart）
//     bg:boot                上一次在生成途中被杀掉之后重新打开：不能有消息还卡在“生成中”
// 不带参数时不跑这一段（只跑原来的登录自检）。
// 观察：adb logcat | grep AIP-SELFTEST
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../core/models/chat_input_data.dart';
import '../core/providers/settings_provider.dart';
import '../core/services/chat/chat_service.dart';
import '../core/services/mobile_background.dart';
import '../features/home/controllers/home_page_controller.dart';
import 'aip_network_guard.dart';
import 'aip_selftest.dart';
import 'aip_selftest_asr.dart';
import 'aip_stall.dart';

abstract final class AipBgSelfTest {
  static const MethodChannel _native = MethodChannel('aip/selftest');
  static bool _started = false;
  static int _chunksSent = 0;
  static int _serverRequests = 0;
  static int? _stallAfter;
  // “起标题”的请求：拖多久才回答、回答什么、什么时候到的、答了没有
  static int _titleDelay = 0;
  static String _titleText = '后台自检';
  static DateTime? _titleAskedAt;
  static bool _titleAnswered = false;
  static int _heldTicks = 0;
  // “过载”自检：前几次对话请求回过载、对话请求一共来了几次
  static int _busyFirst = 0;
  static int _chatRequests = 0;
  static const String _piece = '后台自检第';

  static void _log(String m) => AipSelfTest.log('BG $m');

  static void _sse(HttpResponse res, String name, Map<String, dynamic> data) =>
      res.add(utf8.encode('event: $name\ndata: ${jsonEncode(data)}\n\n'));

  static Map<String, dynamic> _message(String text) => {
    'id': 'msg_selftest_$_serverRequests',
    'type': 'message',
    'role': 'assistant',
    'model': 'claude-opus-5-5',
    'content': [
      if (text.isNotEmpty) {'type': 'text', 'text': text},
    ],
    'stop_reason': text.isEmpty ? null : 'end_turn',
    'usage': {'input_tokens': 5, 'output_tokens': 3},
  };

  /// 假网关：Claude 的流式格式。对话的请求每秒吐一小段、共 [seconds] 段
  /// （[_stallAfter] 不为空时吐到那一段就不再发、也不断开）；之后的请求（自动起标题）马上答完。
  static Future<int> _startGateway(int seconds) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      final body = await utf8.decodeStream(req);
      _log('gateway got ${req.method} $path bytes=${body.length}');
      final res = req.response;
      if (path != '/v1/messages') {
        res.statusCode = 404;
        res.headers.contentType = ContentType.json;
        res.write('{"error":{"message":"selftest"}}');
        await res.close();
        return;
      }
      _serverRequests++;
      final streaming = body.contains('"stream":true');
      // “起标题”的请求：不是流式的，或者带着起标题那段提示词（里面有 <content> 这个标记）
      final isTitleRequest = !streaming || body.contains('<content>');
      if (isTitleRequest) {
        _titleAskedAt = DateTime.now();
        if (_titleDelay > 0) {
          _log('gateway: title request arrived, answering in ${_titleDelay}s');
          await Future<void>.delayed(Duration(seconds: _titleDelay));
        }
      }
      if (!streaming) {
        res.headers.contentType = ContentType.json;
        res.add(utf8.encode(jsonEncode(_message(_titleText))));
        await res.close();
        _titleAnswered = true;
        _log('gateway: title answered');
        return;
      }
      res.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      res.bufferOutput = false;
      try {
        _sse(res, 'message_start', {
          'type': 'message_start',
          'message': _message(''),
        });
        if (!isTitleRequest) {
          _chatRequests++;
          if (_chatRequests <= _busyFirst) {
            // 开头（带用量的 message_start）之后紧跟一行过载：这时还没有任何回复内容
            _sse(res, 'error', {
              'type': 'error',
              'error': {'type': 'overloaded_error', 'message': 'Overloaded'},
            });
            await res.close();
            _log(
              'gateway: answered chat request #$_chatRequests with overloaded',
            );
            return;
          }
        }
        _sse(res, 'content_block_start', {
          'type': 'content_block_start',
          'index': 0,
          'content_block': {'type': 'text', 'text': ''},
        });
        await res.flush();
        if (isTitleRequest) {
          _sse(res, 'content_block_delta', {
            'type': 'content_block_delta',
            'index': 0,
            'delta': {'type': 'text_delta', 'text': _titleText},
          });
          _titleAnswered = true;
        } else {
          for (var i = 1; i <= seconds; i++) {
            await Future<void>.delayed(const Duration(seconds: 1));
            _sse(res, 'content_block_delta', {
              'type': 'content_block_delta',
              'index': 0,
              'delta': {'type': 'text_delta', 'text': '$_piece$i段。'},
            });
            await res.flush();
            _chunksSent = math.max(_chunksSent, i);
            if (_stallAfter != null && i >= _stallAfter!) {
              _log('gateway stalls after chunk=$i (connection stays open)');
              // 不再发任何数据，也不关连接；等对面自己放弃
              await res.done.catchError((Object _) => res);
              _log('gateway: client gave up the stalled connection');
              return;
            }
          }
        }
        _sse(res, 'content_block_stop', {
          'type': 'content_block_stop',
          'index': 0,
        });
        _sse(res, 'message_delta', {
          'type': 'message_delta',
          'delta': {'stop_reason': 'end_turn', 'stop_sequence': null},
          'usage': {'output_tokens': seconds * 6},
        });
        _sse(res, 'message_stop', {'type': 'message_stop'});
        await res.close();
      } catch (e) {
        _log('gateway write failed at chunk=$_chunksSent ${e.runtimeType}');
      }
    });
    return server.port;
  }

  static int _pieces(String text) => _piece.allMatches(text).length;

  static Future<bool> _nativeBool(String method) async {
    try {
      return await _native.invokeMethod<bool>(method) ?? false;
    } catch (e) {
      _log('$method FAILED ${e.runtimeType}');
      return false;
    }
  }

  /// 所有会话里，助手消息各收到了几段、有几条还标着“生成中”。
  static Future<({List<int> pieces, int stuck, int total})> _scan(
    ChatService chats,
  ) async {
    final pieces = <int>[];
    var stuck = 0, total = 0;
    for (final c in chats.getAllConversations()) {
      for (final m in await chats.loadMessages(c.id)) {
        total++;
        if (m.isStreaming) stuck++;
        if (m.role == 'assistant') pieces.add(_pieces(m.content));
      }
    }
    return (pieces: pieces, stuck: stuck, total: total);
  }

  /// 主界面准备好后由 HomePageController 调用（只在自检包里）。
  static Future<void> homeReady(
    HomePageController controller,
    BuildContext context,
  ) async {
    if (_started) return;
    _started = true;
    String? arg;
    try {
      arg = await _native.invokeMethod<String>('arg');
    } catch (e) {
      _log('no native hook (${e.runtimeType})');
    }
    if (arg == null || !arg.startsWith('bg:')) return;
    if (!context.mounted) return;
    final parts = arg.split(':');
    // 末尾加 :perm —— 发消息之前先把通知权限的系统对话框调出来并等 14 秒
    //（这时界面是静止的，外面的脚本才认得出对话框；见 aip-scratch/tap_allow.sh）
    final askPermission = parts.remove('perm');
    final mode = parts.length > 1 ? parts[1] : 'fgs';
    final chats = context.read<ChatService>();
    if (mode == 'boot') {
      final scan = await _scan(chats);
      _log(
        'boot conversations=${chats.getAllConversations().length} '
        'messages=${scan.total} stuckStreaming=${scan.stuck} '
        'assistantPieces=${scan.pieces} '
        'uiStreaming=${controller.messages.any((m) => m.isStreaming)}',
      );
      _log(scan.stuck == 0 && scan.total > 0 ? 'PASS' : 'FAIL');
      return;
    }
    if (mode == 'asr') {
      // 语音输入的真机联调（见 aip_selftest_asr.dart）
      await AipAsrSelfTest.run(controller, context, parts);
      return;
    }
    final seconds = parts.length > 2 ? (int.tryParse(parts[2]) ?? 60) : 60;
    final extra = parts.length > 3 ? int.tryParse(parts[3]) : null;
    final fgs = mode != 'nofgs';
    if (mode == 'stall' || mode == 'watchdog') _stallAfter = 5;
    if (mode == 'title') {
      _titleDelay = extra ?? 20;
      _titleText = '模型起的标题';
    }
    if (mode == 'busy') _busyFirst = extra ?? 2;
    if (mode == 'stall' && extra != null) {
      AipStall.debugIdleOverride = Duration(seconds: extra);
    }
    if (mode == 'watchdog') {
      AipStall.debugHeartbeatDisabled = true;
      AipStall.debugIdleOverride = const Duration(minutes: 30);
      AipStall.debugWatchdogSeconds = extra ?? 20;
    }
    _log(
      'start mode=$mode seconds=$seconds extra=$extra '
      'idle=${AipStall.idleFor(claude: true, stream: true).inSeconds}s '
      'watchdog=${AipStall.watchdogSeconds}s',
    );

    final port = await _startGateway(seconds);
    // 发往网关的连接改接到本机的假网关（和 test/aip 里的做法一样）
    // ignore: invalid_use_of_visible_for_testing_member
    AipNetworkGuard.debugGatewayConnector = (url) =>
        Socket.startConnect(InternetAddress.loopbackIPv4, port);

    if (!context.mounted) return;
    final settings = context.read<SettingsProvider>();
    await settings.loaded;
    await settings.setMobileBackground(
      settings.mobileBackground.copyWith(
        androidEnabled: fgs,
        notificationsEnabled: true,
      ),
    );
    _log(
      'settings androidEnabled=${settings.mobileBackground.androidEnabled} '
      'model=${settings.currentModelProvider}/${settings.currentModelId}',
    );

    if (askPermission) {
      try {
        final asked = await const MethodChannel(
          'app.mobile_background',
        ).invokeMethod<bool>('requestNotificationsOnce');
        _log('notification permission dialog requested=$asked');
      } catch (e) {
        _log('permission request FAILED ${e.runtimeType}');
      }
      await Future<void>.delayed(const Duration(seconds: 14));
    }
    await Future<void>.delayed(const Duration(seconds: 5));
    final sw = Stopwatch()..start();
    final coordinator = MobileBackgroundCoordinator.instance;
    await coordinator.refreshStatus();
    _log(
      'notifications authorized=${coordinator.status.flag('notificationsAuthorized')}',
    );
    var maxTasks = 0;
    var lastTick = 0;
    var maxGap = 0;
    int activeTasks() =>
        int.tryParse(coordinator.status.text('activeTasks')) ?? 0;
    final ticker = Timer.periodic(const Duration(seconds: 2), (_) async {
      final now = sw.elapsedMilliseconds;
      final gap = now - lastTick;
      if (lastTick != 0 && gap > maxGap) maxGap = gap;
      lastTick = now;
      await coordinator.refreshStatus();
      maxTasks = math.max(maxTasks, activeTasks());
      final scan = await _scan(chats);
      final fgsNow = coordinator.status.flag('foregroundServiceActive');
      final wakeNow = await _nativeBool('wakeLockHeld');
      final titlePending = _titleAskedAt != null && !_titleAnswered;
      if (titlePending && fgsNow && wakeNow) _heldTicks++;
      _log(
        't=${(now / 1000).toStringAsFixed(0)}s gap=${gap}ms '
        'life=${WidgetsBinding.instance.lifecycleState?.name} '
        'sent=$_chunksSent got=${scan.pieces} stuck=${scan.stuck} '
        'tasks=${activeTasks()} fgs=$fgsNow wake=$wakeNow'
        '${titlePending ? ' titlePending' : ''}',
      );
    });

    Future<void> send(String label) async {
      _log('sending message $label');
      unawaited(
        controller
            .sendMessage(const ChatInputData(text: '后台自检：请慢慢回复'))
            .then((r) => _log('sendMessage $label returned $r'))
            .catchError(
              (Object e) => _log('sendMessage $label FAILED ${e.runtimeType}'),
            ),
      );
    }

    await send('A');
    if (mode == 'multi') {
      // 自检是绕过输入栏直接发的消息，第一个会话在草稿登记里一直算“还没发过消息的新会话”，
      // 照常新建会话拿回来的还是它自己，第二条消息就会排进第一个会话的队列
      //（0.1.9 头两次在真机上跑就是这样）。所以这里要一个全新的会话，不复用。
      final firstId = controller.currentConversation?.id;
      for (var i = 0; i < 40 && _chunksSent < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      final second = await controller.debugCreateConversationForSelfTest();
      _log(
        'second conversation created=${second != null} '
        'isCurrent=${second != null && controller.currentConversation?.id == second.id} '
        'sameAsFirst=${second?.id == firstId} afterChunk=$_chunksSent',
      );
      await send('B');
    }

    // 发出 6 秒后自己退到后台
    await Future<void>.delayed(const Duration(seconds: 6));
    _log(
      'moved to background ok=${await _nativeBool('toBack')} at chunk=$_chunksSent',
    );

    Future<bool> waitFor(Future<bool> Function() done, int limitSeconds) async {
      final until = sw.elapsed.inSeconds + limitSeconds;
      while (sw.elapsed.inSeconds < until) {
        await Future<void>.delayed(const Duration(seconds: 1));
        if (await done()) return true;
      }
      return false;
    }

    Future<bool> idle() async {
      final scan = await _scan(chats);
      return scan.stuck == 0 && scan.pieces.isNotEmpty;
    }

    var pass = false;
    var detail = '';
    if (mode == 'stop') {
      await Future<void>.delayed(const Duration(seconds: 8));
      final at = _chunksSent;
      _log('pressing stop (service STOP action) at chunk=$at');
      await _nativeBool('stop');
      final stopped = await waitFor(idle, 20);
      await Future<void>.delayed(const Duration(seconds: 3));
      await coordinator.refreshStatus();
      final scan = await _scan(chats);
      final got = scan.pieces.isEmpty ? 0 : scan.pieces.first;
      final service = coordinator.status.flag('foregroundServiceActive');
      final wake = await _nativeBool('wakeLockHeld');
      pass = stopped && got > 0 && got < seconds && !service && !wake;
      detail = 'stoppedAt=$at kept=$got of=$seconds fgs=$service wake=$wake';
    } else if (mode == 'stall' || mode == 'watchdog') {
      final limit = mode == 'stall'
          ? AipStall.idleFor(claude: true, stream: true).inSeconds
          : AipStall.watchdogSeconds;
      final stalledAt = Stopwatch();
      await waitFor(() async => _chunksSent >= (_stallAfter ?? 5), 60);
      stalledAt.start();
      final ended = await waitFor(idle, limit + 90);
      final took = stalledAt.elapsed.inSeconds;
      await Future<void>.delayed(const Duration(seconds: 3));
      await coordinator.refreshStatus();
      final scan = await _scan(chats);
      final got = scan.pieces.isEmpty ? 0 : scan.pieces.first;
      final service = coordinator.status.flag('foregroundServiceActive');
      final wake = await _nativeBool('wakeLockHeld');
      final error = coordinator.status.text('lastError');
      pass =
          ended &&
          !service &&
          !wake &&
          took >= limit - 2 &&
          (mode == 'stall' || error.contains('watchdog'));
      detail =
          'limit=${limit}s endedAfter=${took}s kept=$got fgs=$service '
          'wake=$wake lastError=$error';
    } else if (mode == 'twice') {
      Future<bool> done(int rounds) async {
        final scan = await _scan(chats);
        return scan.stuck == 0 &&
            scan.pieces.where((n) => n == seconds).length >= rounds;
      }

      final first = await waitFor(() => done(1), seconds + 60);
      // 等标题起完、完成通知换好标题，再在同一个对话里发第二条（这时应用在后台）
      await Future<void>.delayed(const Duration(seconds: 6));
      await send('A2');
      final second = await waitFor(() => done(2), seconds + 60);
      await Future<void>.delayed(const Duration(seconds: 4));
      final scan = await _scan(chats);
      pass = first && second && scan.stuck == 0;
      detail =
          'first=$first second=$second pieces=${scan.pieces} '
          'conversations=${chats.getAllConversations().length} '
          'lastError=${coordinator.status.text('lastError')}';
    } else if (mode == 'busy') {
      // 重试 2 次要等 3 + 10 秒；这期间应用已经退到后台
      final ended = await waitFor(idle, seconds + 60);
      await Future<void>.delayed(const Duration(seconds: 3));
      await coordinator.refreshStatus();
      final scan = await _scan(chats);
      var last = '';
      for (final c in chats.getAllConversations()) {
        for (final m in await chats.loadMessages(c.id)) {
          if (m.role == 'assistant') last = m.content;
        }
      }
      final service = coordinator.status.flag('foregroundServiceActive');
      final wake = await _nativeBool('wakeLockHeld');
      final recovers = _busyFirst <= 2;
      final humane =
          last.startsWith('模型那边暂时繁忙，已经自动重试了 2 次还是不行') &&
          last.contains('<details>') &&
          last.contains('overloaded_error: Overloaded') &&
          !last.contains('Provider error') &&
          !last.contains('HttpException');
      pass =
          ended &&
          scan.stuck == 0 &&
          !service &&
          !wake &&
          (recovers
              ? scan.pieces.contains(seconds) && _chatRequests == _busyFirst + 1
              : humane && _chatRequests == 3);
      detail =
          'busyFirst=$_busyFirst chatRequests=$_chatRequests '
          'pieces=${scan.pieces} humane=$humane fgs=$service wake=$wake '
          'took=${sw.elapsed.inSeconds}s '
          'bubble="${last.length > 60 ? last.substring(0, 60) : last}"';
    } else if (mode == 'title') {
      await waitFor(() async => _titleAnswered, seconds + _titleDelay + 60);
      await Future<void>.delayed(const Duration(seconds: 5));
      await coordinator.refreshStatus();
      final scan = await _scan(chats);
      final titles = [for (final c in chats.getAllConversations()) c.title];
      final service = coordinator.status.flag('foregroundServiceActive');
      final wake = await _nativeBool('wakeLockHeld');
      pass =
          scan.pieces.contains(seconds) &&
          scan.stuck == 0 &&
          _heldTicks >= 2 &&
          titles.contains(_titleText) &&
          !service &&
          !wake;
      detail =
          'titleDelay=${_titleDelay}s heldTicks=$_heldTicks titles=$titles '
          'pieces=${scan.pieces} fgs=$service wake=$wake '
          'lastError=${coordinator.status.text('lastError')}';
    } else {
      final wanted = mode == 'multi' ? 2 : 1;
      await waitFor(() async {
        final scan = await _scan(chats);
        return scan.stuck == 0 &&
            scan.pieces.where((n) => n == seconds).length >= wanted;
      }, seconds + 60);
      await Future<void>.delayed(const Duration(seconds: 3));
      await coordinator.refreshStatus();
      final scan = await _scan(chats);
      final complete = scan.pieces.where((n) => n == seconds).length;
      final service = coordinator.status.flag('foregroundServiceActive');
      final wake = await _nativeBool('wakeLockHeld');
      pass =
          complete == wanted &&
          scan.stuck == 0 &&
          (mode != 'multi' || maxTasks == 2) &&
          (!fgs || (!service && !wake));
      detail =
          'complete=$complete of=$wanted pieces=${scan.pieces} '
          'stuck=${scan.stuck} maxTasks=$maxTasks fgs=$service wake=$wake '
          'lastError=${coordinator.status.text('lastError')}';
    }
    ticker.cancel();
    // 对话标题：假网关对“起标题”的请求回的是“后台自检”，起成了就该是它；
    // 没起成（比如被停止的那条）应是第一条消息的开头或默认名
    await Future<void>.delayed(const Duration(seconds: 2));
    _log('titles=${[for (final c in chats.getAllConversations()) c.title]}');
    _log(
      'result mode=$mode requests=$_serverRequests sent=$_chunksSent '
      'maxGap=${maxGap}ms life=${WidgetsBinding.instance.lifecycleState?.name} '
      '$detail',
    );
    _log(pass ? 'PASS' : 'FAIL');
  }
}
