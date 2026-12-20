// “Pilot 配置”里的“对比回答怎么排”（0.2.9 从“偏好设置”挪过来）：
// 标签切换（默认）/ 上下卡片。横屏够宽时自动两栏，不在这里选。
// 对比回答旁边的小切换按钮改的是同一项设置（settings.aipCompareLayout）。
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/providers/settings_provider.dart';
import '../../icons/lucide_adapter.dart';
import '../../shared/widgets/ios_settings_rows.dart';
import '../../shared/widgets/section_card.dart';
import '../../theme/app_semantic_colors.dart';
import '../aip_compare.dart';

class AipCompareLayoutSection extends StatelessWidget {
  const AipCompareLayoutSection({super.key});

  @override
  Widget build(BuildContext context) {
    final layout = context.watch<SettingsProvider>().aipCompareLayout;
    final cs = Theme.of(context).colorScheme;
    return SectionCard(
      children: [
        IosNavRow(
          key: const ValueKey('aip-compare-layout-row'),
          icon: Lucide.Columns2,
          label: AipCompare.layoutTitle,
          detailText: layout == AipCompareLayout.cards
              ? AipCompare.layoutCards
              : AipCompare.layoutTabs,
          onTap: () => _showSheet(context),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          child: Text(
            AipCompare.layoutLandscapeHint,
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: cs.onSurface.withValues(alpha: 0.55),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _showSheet(BuildContext context) async {
    final current = context.read<SettingsProvider>().aipCompareLayout;
    final choice = await showModalBottomSheet<AipCompareLayout>(
      context: context,
      backgroundColor: context.overlaySurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          key: const ValueKey('aip-compare-layout-sheet'),
          padding: const EdgeInsets.only(top: 16, bottom: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  AipCompare.layoutLandscapeHint,
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(
                      ctx,
                    ).colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              _SheetOption(
                icon: Lucide.Columns2,
                label: '${AipCompare.layoutTabs}（${AipCompare.layoutTabsHint}）',
                selected: current == AipCompareLayout.tabs,
                onTap: () => Navigator.of(ctx).pop(AipCompareLayout.tabs),
              ),
              _SheetDivider(),
              _SheetOption(
                icon: Lucide.Rows2,
                label:
                    '${AipCompare.layoutCards}（${AipCompare.layoutCardsHint}）',
                selected: current == AipCompareLayout.cards,
                onTap: () => Navigator.of(ctx).pop(AipCompareLayout.cards),
              ),
            ],
          ),
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    await context.read<SettingsProvider>().setAipCompareLayout(choice);
  }
}

class _SheetOption extends StatelessWidget {
  const _SheetOption({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            SizedBox(
              width: 24,
              child: Icon(icon, size: 20, color: cs.onSurface),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                label,
                style: TextStyle(fontSize: 15, color: cs.onSurface),
              ),
            ),
            if (selected) ...[
              const SizedBox(width: 8),
              Icon(Lucide.Check, size: 18, color: cs.primary),
            ],
          ],
        ),
      ),
    );
  }
}

class _SheetDivider extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Divider(
      height: 1,
      thickness: 0.6,
      indent: 16,
      endIndent: 16,
      color: cs.outlineVariant.withValues(alpha: 0.18),
    );
  }
}
