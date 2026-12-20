// “Pilot 配置”里的后台继续回复（0.2.9 从“偏好设置”挪过来）：
// 切到后台继续回复、回复完成提醒、任务状态隐私 三个常用开关放在这里，
// 默认仍然都是打开、行为不变；更多设置（悬浮窗、实时活动、权限等）点最下面一行进原页面。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/models/mobile_background_settings.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/services/mobile_background.dart';
import '../../features/settings/pages/mobile_background_settings_page.dart';
import '../../icons/lucide_adapter.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/widgets/ios_settings_rows.dart';
import '../../shared/widgets/section_card.dart';

class AipBackgroundSection extends StatefulWidget {
  const AipBackgroundSection({super.key, this.coordinator, this.platform});

  final MobileBackgroundCoordinator? coordinator;
  final TargetPlatform? platform;

  @override
  State<AipBackgroundSection> createState() => _AipBackgroundSectionState();
}

class _AipBackgroundSectionState extends State<AipBackgroundSection> {
  late final coordinator =
      widget.coordinator ?? MobileBackgroundCoordinator.instance;
  bool get _android =>
      (widget.platform ?? defaultTargetPlatform) == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    coordinator.addListener(_statusChanged);
    // 测试里没有原生通道时不能把页面弄崩：拿不到状态就当“未授权”，开关本身照常可用。
    unawaited(
      coordinator
          .initialize()
          .then((_) => coordinator.refreshStatus())
          .catchError((Object _) {}),
    );
  }

  void _statusChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    coordinator.removeListener(_statusChanged);
    super.dispose();
  }

  Future<void> _save(
    MobileBackgroundSettings value, {
    String? permission,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final settings = context.read<SettingsProvider>();
    await settings.setMobileBackground(value);
    // A slower earlier write must not reapply a switch the user just changed.
    if (!identical(settings.mobileBackground, value)) return;
    await coordinator.configure(settings.mobileBackground, l10n);
    if (permission != null) await coordinator.requestPermission(permission);
    await coordinator.refreshStatus();
  }

  Widget _toggle(
    String key,
    IconData icon,
    String title,
    String detail,
    bool value,
    Future<void> Function(bool) change,
  ) => IosSwitchRow(
    key: ValueKey(key),
    icon: icon,
    label: title,
    subtitle: detail,
    value: value,
    onChanged: (v) => unawaited(change(v)),
  );

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final value = context.watch<SettingsProvider>().mobileBackground;
    final status = coordinator.status;
    final rows = <Widget>[
      _toggle(
        'aip-background-execution',
        Lucide.Activity,
        _android ? l.backgroundAndroidEnabled : l.backgroundIosEnabled,
        _android
            ? l.backgroundAndroidEnabledDetail
            : l.backgroundIosEnabledDetail,
        _android ? value.androidEnabled : value.iosEnabled,
        (on) => _save(
          _android
              ? value.copyWith(androidEnabled: on)
              : value.copyWith(iosEnabled: on),
        ),
      ),
      _toggle(
        'aip-background-notifications',
        Lucide.Bell,
        l.backgroundNotifications,
        l.backgroundNotificationsDetail,
        value.notificationsEnabled,
        (on) => _save(
          value.copyWith(notificationsEnabled: on),
          permission: on && !status.flag('notificationsAuthorized')
              ? 'notifications'
              : null,
        ),
      ),
      _toggle(
        'aip-background-privacy',
        Lucide.Shield,
        l.backgroundPrivacy,
        l.backgroundPrivacyDetail,
        value.privacyMode,
        (on) => _save(value.copyWith(privacyMode: on)),
      ),
      IosNavRow(
        key: const ValueKey('aip-background-more'),
        icon: Lucide.Settings,
        label: '更多后台设置',
        subtitle: '悬浮窗、实时活动、通知权限等',
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) =>
                MobileBackgroundSettingsPage(coordinator: coordinator),
          ),
        ),
      ),
    ];
    return SectionCard(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) const IosRowDivider(),
          rows[i],
        ],
      ],
    );
  }
}
