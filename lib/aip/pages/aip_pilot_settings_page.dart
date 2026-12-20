// “Pilot 配置”二级页（0.2.8）：把属于本平台的配置集中在一起——
// 账号卡片、分组（API 密钥登录时隐藏）、Claude Code 模拟开关、语音输入（蓝牙耳机麦克风开关）。
// 各组件逻辑不变，只是从设置页一级列表挪到这里；一级列表只留入口。
import 'package:flutter/material.dart';

import '../../core/services/haptics.dart';
import '../../icons/lucide_adapter.dart';
import '../../l10n/app_localizations.dart';
import '../../theme/app_font_weights.dart';
import '../aip_config.dart';
import '../aip_session.dart';
import 'aip_account_card.dart';
import 'aip_claude_identity_section.dart';
import 'aip_group_section.dart';
import 'aip_voice_section.dart';

class AipPilotSettingsPage extends StatelessWidget {
  const AipPilotSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;

    Widget header(String text, {bool first = false}) => Padding(
      padding: EdgeInsets.fromLTRB(12, first ? 2 : 12, 12, 6),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          fontWeight: AppFontWeights.semibold,
          color: cs.onSurface.withValues(alpha: 0.8),
        ),
      ),
    );

    return Scaffold(
      appBar: AppBar(
        leading: Tooltip(
          message: l10n.settingsPageBackButton,
          child: _TactileIconButton(
            icon: Lucide.ArrowLeft,
            color: cs.onSurface,
            size: 22,
            onTap: () => Navigator.of(context).maybePop(),
          ),
        ),
        title: const Text('Pilot 配置'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        children: [
          header('账号', first: true),
          const AipAccountCard(),

          // AI Pilot：自己切换分组（Claude、GPT 各自选）；用 API 密钥登录时没有
          ListenableBuilder(
            listenable: AipSession.instance,
            builder: (context, _) {
              if (AipSession.instance.keyMode) return const SizedBox.shrink();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  header('分组'),
                  const AipGroupSection(),
                ],
              );
            },
          ),

          // AI Pilot：发往本平台网关的请求带不带 Claude Code 兼容格式（默认开）
          const SizedBox(height: 12),
          header('Claude 请求'),
          const AipClaudeIdentitySection(),

          // AI Pilot：语音输入（连着蓝牙耳机时用耳机麦克风）
          if (AipFeatures.voiceInput) ...[
            const SizedBox(height: 12),
            header('语音输入'),
            const AipVoiceSection(),
          ],

          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

// Icon-only tactile button for AppBar: no ripple, slight press scale
// （与设置页的返回按钮一致）
class _TactileIconButton extends StatefulWidget {
  const _TactileIconButton({
    required this.icon,
    required this.color,
    required this.onTap,
    this.size = 22,
  });

  final IconData icon;
  final Color color;
  final VoidCallback onTap;
  final double size;

  @override
  State<_TactileIconButton> createState() => _TactileIconButtonState();
}

class _TactileIconButtonState extends State<_TactileIconButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final base = widget.color;
    final pressColor = base.withValues(alpha: 0.7);
    final icon = Icon(
      widget.icon,
      size: widget.size,
      color: _pressed ? pressColor : base,
    );

    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: () {
          Haptics.light();
          widget.onTap();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: icon,
        ),
      ),
    );
  }
}
