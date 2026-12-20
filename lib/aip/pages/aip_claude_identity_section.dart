// “Pilot 配置”页里“Claude 请求”那一块：发往本平台网关的请求带不带 Claude Code 兼容格式
// （开关，默认开；0.2.8 起标题叫“Claude Code 模拟”，不写说明）。
import 'package:flutter/material.dart';

import '../../shared/widgets/section_card.dart';
import '../aip_claude_identity.dart';

class AipClaudeIdentitySection extends StatelessWidget {
  const AipClaudeIdentitySection({super.key});

  @override
  Widget build(BuildContext context) {
    final identity = AipClaudeIdentity.instance;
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
        ],
      ),
    );
  }
}
