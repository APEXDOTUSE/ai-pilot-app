// 登录之后在后台做的两件事：核对这台手机的专用密钥，从网关取模型清单。
// 取不到时保持现状（第一次用预置清单）。
import '../core/providers/settings_provider.dart';
import 'aip_diag.dart';
import 'aip_session.dart';
import 'gateway_api.dart';

abstract final class AipProviderSync {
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

  /// 同一时间只跑一遍；出错不抛出。
  static Future<void> refresh(SettingsProvider settings) {
    AipProviderSync.settings = settings;
    return _running ??= _refresh(settings).whenComplete(() => _running = null);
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
