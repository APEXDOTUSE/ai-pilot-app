// “Pilot 配置”页里“Claude 请求”那一块：
// - 发往本平台网关的请求带不带 Claude Code 兼容格式（开关，默认开；0.2.8 起标题叫“Claude Code 模拟”，不写说明）。
// - 0.2.10：显示思考过程（默认关；打开后思考内容默认折叠成一行，点一下展开）。
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/providers/settings_provider.dart';
import '../../shared/widgets/section_card.dart';
import '../aip_claude_identity.dart';

class AipClaudeIdentitySection extends StatelessWidget {
  const AipClaudeIdentitySection({super.key});

  @override
  Widget build(BuildContext context) {
    final identity = AipClaudeIdentity.instance;
    final settings = context.watch<SettingsProvider>();
    return ListenableBuilder(
      listenable: identity,
      builder: (context, _) => SectionCard(
        children: [
          // 卡片有底色：开关行的点按效果要画在它自己的 Material 上
          Material(
            type: MaterialType.transparency,
            child: SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              title: const Text(
                'Claude Code 模拟',
                style: TextStyle(fontSize: 15),
              ),
              value: identity.enabled,
              onChanged: identity.setEnabled,
            ),
          ),
          Material(
            type: MaterialType.transparency,
            child: SwitchListTile(
              key: const ValueKey('aip-thinking-switch'),
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              title: const Text('显示思考过程', style: TextStyle(fontSize: 15)),
              subtitle: const Text(
                '关闭时只显示回答；开启后思考过程折叠成一行（如“思考了 5 秒”），点一下展开',
                style: TextStyle(fontSize: 12),
              ),
              value: settings.aipShowThinking,
              onChanged: settings.setAipShowThinking,
            ),
          ),
        ],
      ),
    );
  }
}
