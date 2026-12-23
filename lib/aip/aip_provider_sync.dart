// 登录之后在后台做的两件事：核对这台手机的专用密钥，从网关取模型清单。
// 取不到时保持现状（第一次用预置清单）。
//
// 0.2.14：除了冷启动（main.dart 里 settings.loaded 之后调一次）和设置页的“刷新模型列表”，
// app 从后台回到前台（resumed）时也刷新一次——距上一次刷新超过 5 分钟才真的去取，
// 避免来回切应用时反复请求；取不到就保持现状。
import 'package:flutter/widgets.dart';

import '../core/providers/settings_provider.dart';
import 'aip_diag.dart';
import 'aip_session.dart';
import 'gateway_api.dart';

abstract final class AipProviderSync {
  /// 回到前台时两次刷新之间的最小间隔（0.2.14）。
  static const Duration resumeRefreshInterval = Duration(minutes: 5);

  /// 某个服务商从密钥能用的模型里挑出自己的那部分。
  /// Claude 只要 claude- 开头的；Grok 只要 grok 开头的；GPT 要其余的聊天模型
  /// （gpt- / o 系列 / codex / chatgpt，以及认不出归属的，保持 0.2.11 之前的做法）。
  static List<String> modelsFor(AipApp app, List<String> ids) => [
    for (final id in ids)
      if (!isNonChatModelId(id) &&
          switch (app) {
            AipApp.claude => isClaudeModelId(id),
            AipApp.gpt => !isClaudeModelId(id) && !isGrokModelId(id),
            AipApp.grok => isGrokModelId(id),
          })
        id,
  ];

  /// 最近一次用到的设置对象（上报里的“所选模型”从这里读）。
  static SettingsProvider? settings;

  static Future<void>? _running;

  /// 上一次开始刷新（或尝试刷新）的时间；回到前台时按它做 5 分钟节流。
  static DateTime? _lastRefreshAt;

  /// 同一时间只跑一遍；出错不抛出。
  static Future<void> refresh(SettingsProvider settings, {DateTime? now}) {
    AipProviderSync.settings = settings;
    _lastRefreshAt = now ?? DateTime.now();
    return _running ??= _refresh(settings).whenComplete(() => _running = null);
  }

  /// 0.2.14：app 回到前台时调用。距上一次刷新（冷启动 / 手动 / 上次回前台）超过
  /// [resumeRefreshInterval] 才重新取一次；正在刷新、没登录就不动。
  /// 失败保持现状（[refresh] 自己吞错，取到的清单为空也不会覆盖现有模型）。
  static Future<void> refreshOnResume(
    SettingsProvider settings, {
    DateTime? now,
  }) {
    final at = now ?? DateTime.now();
    if (_running != null) return _running!;
    final last = _lastRefreshAt;
    if (last != null && at.difference(last) < resumeRefreshInterval) {
      return Future<void>.value();
    }
    return refresh(settings, now: at);
  }

  /// 0.2.14：装一次前后台监听：app 回到前台（resumed）时按节流刷新模型清单。
  /// 登录后、settings.loaded 之后再装；重复调用只更新用的 settings。
  static void installLifecycle(SettingsProvider settings) {
    AipProviderSync.settings = settings;
    _lifecycleSettings = settings;
    if (_lifecycleInstalled) return;
    try {
      WidgetsBinding.instance.addObserver(_ResumeRefreshObserver());
      _lifecycleInstalled = true;
    } catch (_) {
      // 没有 WidgetsBinding（纯单测）就不装
    }
  }

  static bool _lifecycleInstalled = false;
  static SettingsProvider? _lifecycleSettings;

  /// 仅测试用：清掉节流时间，让下一条用例从干净状态开始。
  @visibleForTesting
  static void debugResetForTest() {
    _lastRefreshAt = null;
  }

  static Future<void> _refresh(SettingsProvider settings) async {
    final session = AipSession.instance;
    if (!session.isLoggedIn) return;
    aipDiag('sync:start');
    try {
      if (await session.recheckKeys()) settings.applyAipSession();
    } catch (_) {
      // 核对不了就用现有的密钥
    }
    final fetched = <String, List<String>>{};
    for (final app in AipApp.values) {
      final key = session.keyFor(app);
      if (key.isEmpty) continue;
      try {
        final ids = fetched[key] ??= await session.api.keyModels(key);
        final models = modelsFor(app, ids);
        aipDiag('sync:models', {
          'app': app.name,
          'all': ids.length,
          'kept': models.length,
        });
        if (models.isNotEmpty) {
          await settings.setAipModels(app.providerKey, models);
        }
      } on ApiError {
        // 取不到：保留上次的清单或预置清单
      } catch (_) {}
    }
    await settings.ensureAipDefaultModels();
    aipDiag('sync:done');
  }
}

class _ResumeRefreshObserver with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final settings = AipProviderSync._lifecycleSettings;
    if (settings == null) return;
    // 失败保持现状：refreshOnResume 不抛出。
    AipProviderSync.refreshOnResume(settings);
  }
}
