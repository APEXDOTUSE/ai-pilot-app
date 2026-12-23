// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-23. See MODIFICATIONS.md.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../aip/aip_background.dart';
import '../../aip/aip_config.dart';
import '../../aip/aip_stall.dart';
import '../../l10n/app_localizations.dart';
import '../models/mobile_background_settings.dart';
import '../providers/settings_provider.dart';
import 'notification_service.dart';

enum BackgroundTaskPhase { requesting, generating, thinking, tool, retrying }

enum BackgroundTaskOutcome { completed, failed, cancelled, interrupted }

class MobileBackgroundStatus {
  const MobileBackgroundStatus([this.values = const {}]);

  final Map<String, dynamic> values;
  bool flag(String key) => values[key] == true;
  String text(String key) => values[key]?.toString() ?? '';
}

class _BackgroundTask {
  _BackgroundTask({
    required this.id,
    required this.conversationId,
    required this.title,
    required this.cancel,
    required this.startedAt,
    required this.scheduled,
    this.scheduledNotify = true,
    this.scheduledPreview = true,
  });

  final String id;
  final String conversationId;
  final String title;
  final Future<void> Function() cancel;
  final DateTime startedAt;
  final bool scheduled;
  final bool scheduledNotify, scheduledPreview;
  BackgroundTaskPhase phase = BackgroundTaskPhase.requesting;
  String toolName = '';
  int tokens = 0;
  bool interrupted = false;
}

/// Owns task identities for both platforms. Native code receives whole snapshots
/// on one serial channel; a late update/finish cannot resurrect a removed run.
class MobileBackgroundCoordinator extends ChangeNotifier
    with WidgetsBindingObserver {
  MobileBackgroundCoordinator({
    TargetPlatform? platform,
    MethodChannel? channel,
    this._notificationSender,
  }) : platform = platform ?? defaultTargetPlatform,
       _channel = channel ?? const MethodChannel('app.mobile_background');

  static final instance = MobileBackgroundCoordinator();
  final TargetPlatform platform;
  final MethodChannel _channel;
  // AI Pilot：不给时，安卓走原生侧发完成通知（要带“锁屏上显示的通用版本”，
  // 通知插件做不到），其他平台走 NotificationService。
  final ChatCompletionNotificationSender? _notificationSender;
  Timer? _heartbeat;

  /// AI Pilot：通知上的标题现取（由 ChatActions 提供）：对话有名字用名字，
  /// 还叫“新对话”时用用户第一条消息的开头（见 lib/aip/aip_titles.dart）。
  /// 不提供或返回空时用开始生成时给的标题。
  String? Function(String conversationId)? titleResolver;

  String _titleOf(_BackgroundTask task) {
    String? resolved;
    try {
      resolved = titleResolver?.call(task.conversationId);
    } catch (_) {}
    final title = (resolved ?? '').trim().isEmpty ? task.title : resolved!;
    return title.trim();
  }

  /// AI Pilot：对话的标题刚起好（或刚改名）。如果这个对话的完成通知还留在通知栏里，
  /// 把通知上的标题换成新的（不再响一次）；通知已经被划掉或点掉就什么都不做。
  Future<void> updateCompletionTitle(String conversationId, String title) {
    if (!supported ||
        platform != TargetPlatform.android ||
        _notificationSender != null ||
        _settings.privacyMode ||
        title.trim().isEmpty) {
      return Future<void>.value();
    }
    return _enqueue(
      () => _channel.invokeMethod<void>('updateCompletion', {
        'conversationId': conversationId,
        'title': title.trim(),
      }),
    );
  }

  /// AI Pilot：有回复在生成时定时向原生侧同步一次，原生侧据此给唤醒锁续期；
  /// 原生侧太久收不到同步会自己停掉前台服务（见 lib/aip/aip_stall.dart）。
  void _ensureHeartbeat() {
    if (AipStall.debugHeartbeatDisabled || _heartbeat != null) return;
    _heartbeat = Timer.periodic(AipStall.heartbeat, (_) {
      if (_tasks.isEmpty && _holds.isEmpty) {
        _stopHeartbeat();
      } else {
        unawaited(_sync());
      }
    });
  }

  void _stopHeartbeat() {
    _heartbeat?.cancel();
    _heartbeat = null;
  }

  // AI Pilot：回复结束后还要再跑一小会儿的收尾工作（现在只有“起标题”）。
  // 有收尾工作时前台服务先不停——否则应用在后台时，这个请求会像 0.1.7 的回复一样被系统断网。
  // 每一项最多留 [AipBackground.titleHoldCap]，到点不管做没做完都放手。
  final Map<String, String> _holds = <String, String>{}; // 标识 → 对话编号

  // AI Pilot（同时问两个模型）：对话里先结束的那几路的结果（对话编号 → 结果），
  // 等最后一路结束时合成一条完成通知。
  final Map<String, List<BackgroundTaskOutcome>> _earlierOutcomes =
      <String, List<BackgroundTaskOutcome>>{};
  final Map<String, Timer> _holdTimers = <String, Timer>{};

  @visibleForTesting
  Set<String> get activeHoldKeys => Set.unmodifiable(_holds.keys);

  void holdWhile(
    String key,
    Future<void> work, {
    required String conversationId,
    Duration? cap,
  }) {
    if (!supported ||
        platform != TargetPlatform.android ||
        !_settings.androidEnabled ||
        _holds.containsKey(key)) {
      return;
    }
    _holds[key] = conversationId;
    void release() {
      _holdTimers.remove(key)?.cancel();
      if (_holds.remove(key) == null) return;
      if (_tasks.isEmpty && _holds.isEmpty) _stopHeartbeat();
      unawaited(_sync());
    }

    _holdTimers[key] = Timer(cap ?? AipBackground.titleHoldCap, release);
    work.then((_) => release(), onError: (Object _) => release());
    _ensureHeartbeat();
    unawaited(_sync());
  }

  // AI Pilot：界面上正在看哪个对话。看到某个对话时，把它留在通知栏里的完成通知撤掉。
  String? _shownConversation;

  /// 界面上正在看的对话变了，或应用刚回到前台（[force]）。
  void conversationShown(String? conversationId, {bool force = false}) {
    if (!supported || platform != TargetPlatform.android) return;
    if (!_foreground || conversationId == null || conversationId.isEmpty) {
      _shownConversation = null;
      return;
    }
    if (!force && _shownConversation == conversationId) return;
    _shownConversation = conversationId;
    unawaited(
      _enqueue(
        () => _channel.invokeMethod<void>('clearCompletion', conversationId),
      ),
    );
  }

  Future<void> _sendCompletion({
    required String conversationId,
    required String title,
    required String body,
  }) async {
    final sender = _notificationSender;
    if (sender != null) {
      return sender(conversationId: conversationId, title: title, body: body);
    }
    if (platform == TargetPlatform.android) {
      await _channel.invokeMethod<void>('showCompletion', {
        'conversationId': conversationId,
        'title': title,
        'body': body,
        'publicTitle': _l10n?.backgroundTaskTitle ?? AipConfig.appName,
        'channelName': AipBackground.completionChannelName,
        'channelDescription': AipBackground.completionChannelDescription,
      });
      return;
    }
    return NotificationService.showChatCompleted(
      conversationId: conversationId,
      title: title,
      body: body,
    );
  }

  final Map<String, _BackgroundTask> _tasks = {};
  MobileBackgroundSettings _settings = const MobileBackgroundSettings();
  MobileBackgroundSettings get settings => _settings;
  MobileBackgroundStatus status = const MobileBackgroundStatus();
  String? lastError;
  AppLocalizations? _l10n;
  int? _overlayProgressColor;
  bool _initialized = false;
  bool _foreground = true;
  bool get isForeground => _foreground;
  bool get supported =>
      !kIsWeb &&
      (platform == TargetPlatform.android || platform == TargetPlatform.iOS);
  String? Function()? visibleConversation;
  Future<void> Function()? pauseSpeech;
  Future<void>? _tail;
  Timer? _updateTimer;
  int _revision = 0;

  @visibleForTesting
  Set<String> get activeTaskIds => Set.unmodifiable(_tasks.keys);

  bool wasInterrupted(String id) => _tasks[id]?.interrupted == true;

  Future<void> initialize() async {
    if (!supported || _initialized) return;
    _initialized = true;
    _foreground =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _channel.setMethodCallHandler(_handleNativeCall);
    await _enqueue(() async {
      final pending = await _channel.invokeMethod<String>(
        'takePendingConversation',
      );
      if (pending != null) NotificationService.openConversation(pending);
    });
  }

  /// Settings can finish loading after the last frame before going background.
  /// Read them after loading, without requiring another widget rebuild.
  Future<void> configureFromSettings(
    SettingsProvider settings,
    AppLocalizations l10n, {
    Color? overlayProgressColor,
  }) async {
    await settings.loaded;
    await configure(
      settings.mobileBackground,
      l10n,
      overlayProgressColor: overlayProgressColor,
    );
  }

  Future<void> configure(
    MobileBackgroundSettings settings,
    AppLocalizations l10n, {
    Color? overlayProgressColor,
  }) async {
    // Settings-only updates retain the latest resolved Flutter theme color.
    final progressColor =
        overlayProgressColor?.toARGB32() ?? _overlayProgressColor;
    final changed =
        jsonEncode(_settings.toJson()) != jsonEncode(settings.toJson()) ||
        _l10n?.localeName != l10n.localeName ||
        _overlayProgressColor != progressColor;
    _settings = settings;
    _l10n = l10n;
    _overlayProgressColor = progressColor;
    await initialize();
    if (changed) {
      if (platform == TargetPlatform.iOS &&
          !_foreground &&
          !settings.backgroundSpeechEnabled) {
        await pauseSpeech?.call();
      }
      await _sync();
    }
  }

  Future<void> start({
    required String id,
    required String conversationId,
    required String title,
    required Future<void> Function() cancel,
    bool scheduled = false,
    bool scheduledNotify = true,
    bool scheduledPreview = true,
  }) async {
    if (!supported || _tasks.containsKey(id)) return;
    _tasks[id] = _BackgroundTask(
      id: id,
      conversationId: conversationId,
      title: title,
      cancel: cancel,
      startedAt: DateTime.now(),
      scheduled: scheduled,
      scheduledNotify: scheduledNotify,
      scheduledPreview: scheduledPreview,
    );
    await initialize();
    _ensureHeartbeat();
    await _sync();
    // AI Pilot：第一次需要时申请通知权限（Android 13+，只问一次）。拒绝了前台服务照样运行，
    // 只是通知栏里看不到“正在回复”、回复完也收不到完成通知。
    if (platform == TargetPlatform.android &&
        !scheduled &&
        AipBackground.shouldAskNotifications(
          foreground: _foreground,
          settings: _settings,
          notificationsAuthorized: status.flag('notificationsAuthorized'),
        )) {
      // 不等结果：权限对话框不该拖住这次生成
      unawaited(
        _enqueue(() => _channel.invokeMethod<void>('requestNotificationsOnce')),
      );
    }
  }

  void update(
    String id, {
    required BackgroundTaskPhase phase,
    int? tokens,
    String toolName = '',
  }) {
    final task = _tasks[id];
    if (task == null) return;
    task.phase = phase;
    task.toolName = toolName;
    if (tokens != null) task.tokens = tokens;
    _updateTimer ??= Timer(const Duration(milliseconds: 500), () {
      _updateTimer = null;
      unawaited(_sync());
    });
  }

  Future<void> finish(
    String id,
    BackgroundTaskOutcome outcome, {
    bool resultPersisted = true,
    String? replyPreview,
  }) async {
    final task = _tasks.remove(id);
    if (task == null) return;
    if (_tasks.isEmpty && _holds.isEmpty) _stopHeartbeat();
    if (task.interrupted) outcome = BackgroundTaskOutcome.interrupted;
    _cancelUpdateTimer();
    // AI Pilot（同时问两个模型）：同一个对话还有别的回复在跑时，这一路先不算“完成”——
    // 记下结果，等最后一路结束再发一条完成通知。
    if (!task.scheduled &&
        _tasks.values.any(
          (other) =>
              !other.scheduled && other.conversationId == task.conversationId,
        )) {
      if (resultPersisted) {
        (_earlierOutcomes[task.conversationId] ??= <BackgroundTaskOutcome>[])
            .add(outcome);
      }
      return _sync();
    }
    final earlier =
        _earlierOutcomes.remove(task.conversationId) ??
        const <BackgroundTaskOutcome>[];
    final lastCancelled = outcome == BackgroundTaskOutcome.cancelled;
    String? compareText;
    if (earlier.isNotEmpty && !lastCancelled) {
      final all = [...earlier, if (resultPersisted) outcome];
      final completed = all
          .where((o) => o == BackgroundTaskOutcome.completed)
          .length;
      final failed = all
          .where(
            (o) =>
                o == BackgroundTaskOutcome.failed ||
                o == BackgroundTaskOutcome.interrupted,
          )
          .length;
      compareText = AipBackground.compareOutcomeText(
        completed: completed,
        failed: failed,
      );
      // 有一路答出来了，这个对话就算“回复好了”
      if (completed > 0) {
        outcome = BackgroundTaskOutcome.completed;
        resultPersisted = true;
      }
    }
    final outcomeText = compareText ?? _outcomeText(outcome);
    final snapshot = _snapshot(
      terminal: {
        ..._taskMap(task),
        'outcome': outcome.name,
        'detail': outcomeText,
        'finishedAt': DateTime.now().millisecondsSinceEpoch,
      },
    );
    await _enqueue(() async {
      final l10n = _l10n;
      if (resultPersisted &&
          (task.scheduled
              ? task.scheduledNotify
              : _settings.notificationsEnabled) &&
          outcome != BackgroundTaskOutcome.cancelled &&
          // AI Pilot：只在应用不在前台时发完成通知；人在应用里（哪怕在看别的会话）不打扰。
          AipBackground.shouldNotifyCompletion(
            foreground: _foreground,
            scheduled: task.scheduled,
            viewingThisConversation:
                visibleConversation?.call() == task.conversationId,
          )) {
        try {
          await _sendCompletion(
            conversationId: task.conversationId,
            title: _settings.privacyMode || _titleOf(task).isEmpty
                ? (l10n?.backgroundTaskTitle ?? AipConfig.appName)
                : _titleOf(task),
            body:
                task.scheduled &&
                    task.scheduledPreview &&
                    !_settings.privacyMode &&
                    outcome == BackgroundTaskOutcome.completed &&
                    replyPreview?.trim().isNotEmpty == true
                ? replyPreview!.trim().characters.take(200).toString()
                : outcomeText,
          );
        } catch (error) {
          _recordError(error);
        }
      }
      // Earlier queued updates retain their active-task snapshot, so they
      // cannot release the iOS assertion before this notification is posted.
      await _sendSnapshot(snapshot);
    });
  }

  String _outcomeText(BackgroundTaskOutcome outcome) => switch (outcome) {
    BackgroundTaskOutcome.completed =>
      _l10n?.backgroundCompleted ?? 'Generation complete',
    BackgroundTaskOutcome.failed =>
      _l10n?.backgroundFailed ?? 'Generation failed',
    BackgroundTaskOutcome.cancelled =>
      _l10n?.backgroundCancelled ?? 'Generation cancelled',
    BackgroundTaskOutcome.interrupted =>
      _l10n?.backgroundInterrupted ?? 'Background generation interrupted',
  };

  Map<String, Object?> _holdMap(String conversationId) {
    String? resolved;
    try {
      resolved = titleResolver?.call(conversationId);
    } catch (_) {}
    final generic = _l10n?.backgroundTaskTitle ?? AipConfig.appName;
    return {
      'conversationId': conversationId,
      'title': _settings.privacyMode || (resolved ?? '').trim().isEmpty
          ? generic
          : resolved!.trim(),
      'detail': AipBackground.finishingText,
    };
  }

  Map<String, Object?> _taskMap(_BackgroundTask task) {
    final detail = switch (task.phase) {
      BackgroundTaskPhase.requesting => _l10n?.backgroundRequesting,
      BackgroundTaskPhase.generating => _l10n?.backgroundGenerating,
      BackgroundTaskPhase.thinking => _l10n?.backgroundThinking,
      BackgroundTaskPhase.tool => _l10n?.backgroundToolRunning,
      BackgroundTaskPhase.retrying => _l10n?.backgroundRetrying,
    };
    return {
      'id': task.id,
      'conversationId': task.conversationId,
      'title': _settings.privacyMode || _titleOf(task).isEmpty
          ? (_l10n?.backgroundTaskTitle ?? AipConfig.appName)
          : _titleOf(task),
      'detail': _settings.privacyMode
          ? (_l10n?.backgroundWorking ?? 'Working')
          : '${detail ?? task.phase.name}${task.phase == BackgroundTaskPhase.tool && task.toolName.isNotEmpty ? ': ${task.toolName}' : ''}',
      'tokens': _settings.privacyMode ? 0 : task.tokens,
      'startedAt': task.startedAt.millisecondsSinceEpoch,
    };
  }

  /// AI Pilot（同时问两个模型）：发给原生侧的任务清单按对话合并——一个对话的两路回复
  /// 在常驻通知上是一条（不会被说成“2 个对话正在回复”）。定时任务不合并。
  List<Map<String, Object?>> _conversationTaskMaps() {
    final groups = <String, List<_BackgroundTask>>{};
    for (final task in _tasks.values) {
      (groups[task.scheduled ? 'scheduled:${task.id}' : task.conversationId] ??=
              <_BackgroundTask>[])
          .add(task);
    }
    return [
      for (final group in groups.values)
        if (group.length == 1)
          _taskMap(group.single)
        else
          {
            ..._taskMap(group.first),
            if (!_settings.privacyMode)
              'detail': AipBackground.compareDetail(group.length),
            'tokens': _settings.privacyMode
                ? 0
                : group.fold<int>(0, (sum, task) => sum + task.tokens),
          },
    ];
  }

  Future<void> _sync() {
    _cancelUpdateTimer();
    final snapshot = _snapshot();
    return _enqueue(() => _sendSnapshot(snapshot));
  }

  Map<String, dynamic> _snapshot({Map<String, Object?>? terminal}) => {
    'revision': ++_revision,
    'settings': {
      ..._settings.toJson(),
      'completionSeconds': _settings.completionVisibility.seconds,
      // AI Pilot：原生看门狗的秒数（这么久没收到同步就停前台服务、放唤醒锁）
      'watchdogSeconds': AipStall.watchdogSeconds,
      'overlayProgressColor': _overlayProgressColor,
    },
    'tasks': _conversationTaskMaps(),
    'terminal': terminal,
    // AI Pilot：回复都结束了但还有收尾工作（起标题）时，让前台服务再留一会儿
    'hold': _holds.isEmpty ? null : _holdMap(_holds.values.first),
    'labels': {
      'app': AipConfig.appName,
      // AI Pilot：系统设置里“通知类别”的名字、同时有多个会话在回复时的通知标题
      'channel': AipBackground.ongoingChannelName,
      // 锁屏上（系统设成隐藏敏感内容时）显示的通用标题，不带会话标题
      'public': _l10n?.backgroundTaskTitle ?? AipConfig.appName,
      'multi': AipBackground.multiTitle(_conversationTaskMaps().length),
      'working': _l10n?.backgroundWorking ?? 'Working',
      'tasks': _l10n?.backgroundTasks ?? 'Tasks',
      'stop': _l10n?.backgroundStopTasks ?? 'Stop tasks',
      'open': _l10n?.backgroundOpenChat ?? 'Open chat',
      'close': _l10n?.commonClose ?? 'Close',
      'completed': _l10n?.backgroundCompleted ?? 'Generation complete',
      'stale': _l10n?.backgroundStale ?? 'Open AI Pilot to check the task.',
    },
  };

  Future<void> _sendSnapshot(Map<String, dynamic> snapshot) async {
    // Redact queued payloads as well when privacy was enabled while a previous
    // native call was still in flight.
    if (_settings.privacyMode) {
      snapshot['settings'] = {
        ...snapshot['settings'] as Map<String, dynamic>,
        'privacyMode': true,
      };
      void redact(Map<String, Object?> task, {bool terminal = false}) {
        task['title'] = _l10n?.backgroundTaskTitle ?? AipConfig.appName;
        if (!terminal) task['detail'] = _l10n?.backgroundWorking ?? 'Working';
        task['tokens'] = 0;
      }

      for (final task in snapshot['tasks'] as List<Map<String, Object?>>) {
        redact(task);
      }
      final terminal = snapshot['terminal'] as Map<String, Object?>?;
      if (terminal != null) redact(terminal, terminal: true);
    }
    final result = await _channel.invokeMapMethod<String, dynamic>(
      'sync',
      snapshot,
    );
    if (result != null) {
      status = MobileBackgroundStatus(result);
      notifyListeners();
    }
  }

  Future<void> refreshStatus() => _enqueue(() async {
    final result = await _channel.invokeMapMethod<String, dynamic>('getStatus');
    if (result != null) status = MobileBackgroundStatus(result);
    notifyListeners();
  });

  /// Called only by explicit settings actions. Neither sync nor status requests
  /// permissions, including when the app is reopened with enabled settings.
  Future<void> requestPermission(String permission) =>
      _settingsAction('requestPermission', permission);

  Future<void> openSettings(String destination) =>
      _settingsAction('openSettings', destination);

  Future<void> _settingsAction(String method, String argument) async {
    if (!supported) return;
    try {
      await _channel.invokeMethod<void>(method, argument);
    } catch (error) {
      _recordError(error);
    }
  }

  /// Await before a real audio source takes ownership; release in all terminal
  /// paths. Native silent audio must never reconfigure an active recording.
  final Set<String> _captureOwners = {};
  bool get hasCaptureAudio => _captureOwners.isNotEmpty;

  Future<void> setAudioOwner(String owner, bool active) async {
    if (platform != TargetPlatform.iOS) return;
    if (owner.startsWith('capture:')) {
      if (active) {
        _captureOwners.add(owner);
        try {
          await pauseSpeech?.call();
        } catch (error) {
          _recordError(error);
        }
      } else {
        _captureOwners.remove(owner);
      }
    }
    await _enqueue(() async {
      await _channel.invokeMethod<void>('audioOwner', {
        'owner': owner,
        'active': active,
      });
    });
  }

  Future<void> _handleNativeCall(MethodCall call) async {
    if (call.method == 'openConversation') {
      final id = call.arguments as String?;
      if (id != null) NotificationService.openConversation(id);
    } else if (call.method == 'cancelTasks' || call.method == 'interrupted') {
      final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
      final ids = (args['ids'] as List? ?? []).cast<String>().toSet();
      // AI Pilot：原生侧一个对话只知道一个任务编号；同一个对话的另一路一起算
      final conversations = <String>{
        for (final t in _tasks.values)
          if (ids.contains(t.id) && !t.scheduled) t.conversationId,
      };
      final tasks = _tasks.values
          .where(
            (t) =>
                ids.contains(t.id) ||
                (!t.scheduled && conversations.contains(t.conversationId)),
          )
          .toList();
      if (call.method == 'interrupted') {
        _recordError(args['reason'] ?? 'background_interrupted');
        for (final task in tasks) {
          task.interrupted = true;
        }
      }
      // A channel callback must not wait for cancellation to call back into the
      // same native sync queue (notably while an iOS assertion is expiring).
      for (final task in tasks) {
        unawaited(task.cancel().catchError(_recordError));
      }
    } else if (call.method == 'pauseSpeech') {
      final pause = pauseSpeech;
      if (pause != null) unawaited(pause().catchError(_recordError));
    } else if (call.method == 'statusChanged') {
      unawaited(refreshStatus());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _foreground = true;
      unawaited(_sync());
      // AI Pilot：回到前台时，正在看的那个对话的完成通知不用留着了
      String? visible;
      try {
        visible = visibleConversation?.call();
      } catch (_) {}
      conversationShown(visible, force: true);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      _foreground = false;
      if (platform == TargetPlatform.iOS &&
          !_settings.backgroundSpeechEnabled) {
        final pause = pauseSpeech;
        if (pause != null) unawaited(pause().catchError(_recordError));
      }
    }
  }

  Future<void> _enqueue(Future<void> Function() operation) {
    if (!supported) return Future<void>.value();
    final previous = _tail;
    final next = previous == null
        ? Future<void>.sync(operation)
        : previous.then((_) => operation());
    return _tail = next.catchError(_recordError);
  }

  void _recordError(Object error) {
    lastError = error.toString();
    debugPrint('[MobileBackground] $error');
    notifyListeners();
  }

  void _cancelUpdateTimer() {
    _updateTimer?.cancel();
    _updateTimer = null;
  }

  @visibleForTesting
  Future<void> flush() async {
    if (_updateTimer != null) await _sync();
    await _tail;
  }

  @override
  void dispose() {
    _stopHeartbeat();
    for (final timer in _holdTimers.values) {
      timer.cancel();
    }
    _holdTimers.clear();
    _holds.clear();
    _cancelUpdateTimer();
    if (_initialized) {
      WidgetsBinding.instance.removeObserver(this);
      _channel.setMethodCallHandler(null);
    }
    super.dispose();
  }
}
