// “关于”页里的两项：发送使用情况（开关）、检查更新。
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../shared/widgets/section_card.dart';
import '../aip_telemetry.dart';
import 'aip_update_ui.dart';

class AipTelemetrySection extends StatefulWidget {
  const AipTelemetrySection({super.key});

  @override
  State<AipTelemetrySection> createState() => _AipTelemetrySectionState();
}

class _AipTelemetrySectionState extends State<AipTelemetrySection> {
  bool _checking = false;

  Future<void> _check() async {
    if (_checking) return;
    setState(() => _checking = true);
    await aipCheckForUpdate(context);
    if (!mounted) return;
    setState(() => _checking = false);
  }

  @override
  Widget build(BuildContext context) {
    final telemetry = AipTelemetry.instance;
    // 上报没启用的环境（测试、非安卓）不显示这一块
    if (telemetry == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurface.withValues(alpha: 0.6);
    return ListenableBuilder(
      listenable: telemetry,
      builder: (context, _) => SectionCard(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 14),
            title: const Text('发送使用情况', style: TextStyle(fontSize: 15)),
            subtitle: Text(
              '帮助我们了解版本分布和出错情况：应用版本、系统版本和机型、登录方式、'
              '账号编号、所用密钥（用于对应到账号）、所选模型、错误代码的次数、网络类型。'
              '不包含任何对话内容、文件、提示词、密码或位置。关闭后只保留检查更新。',
              style: TextStyle(fontSize: 12, height: 1.4, color: muted),
            ),
            value: telemetry.userEnabled,
            onChanged: telemetry.setUserEnabled,
          ),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 14),
            leading: const Icon(LucideIcons.refreshCw, size: 20),
            title: const Text('检查更新', style: TextStyle(fontSize: 15)),
            trailing: _checking
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const AipUpdateBadge(),
                      const SizedBox(width: 6),
                      Icon(LucideIcons.chevronRight, size: 16, color: muted),
                    ],
                  ),
            onTap: _check,
          ),
        ],
      ),
    );
  }
}
