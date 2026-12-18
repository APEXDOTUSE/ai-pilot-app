// 切到后台后回复继续跑：AI Pilot 这边的规则都放在这里。
//
// 机制本身是上游的（前台服务 GenerationForegroundService + MobileBackgroundCoordinator）：
// 有回复在生成时起一个前台服务、挂一条常驻通知，进程就不会被系统当成“后台缓存进程”
// 冻结或断网；回复落库后服务停止。上游把它做成默认关闭的可选项，所以以前一切后台就停。
// AI Pilot 0.1.8 起默认打开，并补了三条规则：
//   1. 通知权限（Android 13+）在第一次有回复生成时问一次，以后不再主动问；
//   2. 完成通知只在应用不在前台时发；
//   3. 通知里的名字用 AI Pilot 的。
import '../core/models/mobile_background_settings.dart';
import 'aip_config.dart';

abstract final class AipBackground {
  /// 默认设置：后台继续回复 + 完成通知都打开。其余（悬浮窗、实时通知等）保持上游默认的关闭。
  static const MobileBackgroundSettings defaults = MobileBackgroundSettings(
    androidEnabled: true,
    notificationsEnabled: true,
  );

  /// 从旧版本升级上来时替用户把这两项打开（只做一次，见 SettingsProvider）。
  static MobileBackgroundSettings withDefaultsOn(MobileBackgroundSettings s) =>
      s.copyWith(androidEnabled: true, notificationsEnabled: true);

  /// 要不要（在这次开始生成时）去问通知权限。真正“只问一次”和系统版本的判断在原生侧
  /// （BackgroundRuntime.requestNotificationsOnce），这里只挡掉明显不该问的情况：
  /// 应用不在前台（弹不出对话框）、用户把两项都关了、已经有权限。
  static bool shouldAskNotifications({
    required bool foreground,
    required MobileBackgroundSettings settings,
    required bool notificationsAuthorized,
  }) =>
      foreground &&
      !notificationsAuthorized &&
      (settings.androidEnabled || settings.notificationsEnabled);

  /// 回复结束时要不要发完成通知。
  /// 普通对话：只在应用不在前台时发。定时任务（这一版已收起）沿用上游规则：
  /// 只要不是正看着那个会话就发。
  static bool shouldNotifyCompletion({
    required bool foreground,
    required bool scheduled,
    required bool viewingThisConversation,
  }) => scheduled ? !(foreground && viewingThisConversation) : !foreground;

  /// 回复结束后，为了让“起标题”的请求也发得出去，前台服务最多再留多久。
  static const Duration titleHoldCap = Duration(seconds: 25);

  /// 这段时间里常驻通知上的那行字。
  static const String finishingText = '正在收尾…';

  /// 同时有多个会话在回复时，常驻通知的标题。[count] 是对话数，不是请求数：
  /// “同时问两个模型”的两路回复算一个对话。
  static String multiTitle(int count) => '$count 个对话正在回复';

  /// 一个对话里有几路回复同时在跑（同时问两个模型）时，常驻通知上的那行字。
  static String compareDetail(int lanes) =>
      lanes == 2 ? '两个模型正在回答…' : '$lanes 个模型正在回答…';

  /// 一个对话的几路回复都结束后，那一条完成通知上的字。
  /// 返回 null = 用普通的文案（只有一路，或者全都没成功）。
  static String? compareOutcomeText({
    required int completed,
    required int failed,
  }) {
    if (completed + failed < 2 || completed == 0) return null;
    if (failed == 0) {
      return completed == 2 ? '两个回答都好了' : '$completed 个回答都好了';
    }
    return failed == 1
        ? '$completed 个回答好了，另一个没成功'
        : '$completed 个回答好了，另外 $failed 个没成功';
  }

  /// 系统设置里两个通知类别的名字。
  static const String ongoingChannelName = '正在回复（切到后台时保持运行）';
  static const String completionChannelName = '回复完成提醒';
  static const String completionChannelDescription =
      '${AipConfig.appName} 在后台把回复生成完时提醒你';
}
