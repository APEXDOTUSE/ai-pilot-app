// AI Pilot（0.2.14）：“Pilot 配置”里的“生图模型”：
// 聊天里的 image_gen 用哪个生图模型。列出账号模型清单里能生图的模型
// （GPT 的 gpt-image-* / chatgpt-image-* / dall-e-*，Grok 的 grok-imagine-image*），
// 选中后保存为设置 settings.aipImageModel；选“默认（自动）”则清空。
// 没有选、或选中的模型已经不在清单里时，聊天里的 image_gen 会按默认偏好回退
// （gpt-image-2.6-sunburst → gpt-image-2，见 AipImageGen.resolveModel）。
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/providers/settings_provider.dart';
import '../../icons/lucide_adapter.dart';
import '../../shared/widgets/ios_settings_rows.dart';
import '../../shared/widgets/section_card.dart';
import '../../theme/app_semantic_colors.dart';
import '../aip_image_gen.dart';
import '../aip_pinned_models.dart';

class AipImageModelSection extends StatelessWidget {
  const AipImageModelSection({super.key});

  static const String defaultLabel = '默认（自动）';

  /// 当前实际会用的模型的显示名（没选或选的已不在清单里时按默认偏好）。
  static String detailLabel(SettingsProvider settings) {
    final available = AipImageGen.availableModels(settings);
    final saved = settings.aipImageModel.trim();
    if (saved.isNotEmpty && available.contains(saved)) {
      return aipModelDisplayName(saved);
    }
    if (available.isEmpty) return defaultLabel;
    return '默认（${aipModelDisplayName(AipImageGen.resolveModel(settings))}）';
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final cs = Theme.of(context).colorScheme;
    return SectionCard(
      children: [
        IosNavRow(
          key: const ValueKey('aip-image-model-row'),
          icon: Lucide.Image,
          label: '生图模型',
          detailText: detailLabel(settings),
          onTap: () => _showSheet(context),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          child: Text(
            '聊天里让它画图时用这个模型；没选或清单里没有时，自动优先 GPT Image 2.6 sunburst，其次 GPT Image 2。',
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
    final settings = context.read<SettingsProvider>();
    final available = AipImageGen.availableModels(settings);
    final saved = settings.aipImageModel.trim();
    final effective = saved.isNotEmpty && available.contains(saved)
        ? saved
        : null;
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: context.overlaySurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(top: 16, bottom: 10),
          child: Column(
            key: const ValueKey('aip-image-model-sheet'),
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  available.isEmpty
                      ? '当前账号没有可用的生图模型（需要 GPT 或 Grok 分组）'
                      : '实际用 ${aipModelDisplayName(AipImageGen.resolveModel(settings))}',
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
                icon: Lucide.Sparkles,
                label: defaultLabel,
                subtitle: '按默认偏好自动挑选',
                selected: effective == null,
                onTap: () => Navigator.of(ctx).pop(''),
              ),
              for (final id in available) ...[
                _SheetDivider(),
                _SheetOption(
                  icon: Lucide.Image,
                  label: aipModelDisplayName(id),
                  subtitle: id,
                  selected: effective == id,
                  onTap: () => Navigator.of(ctx).pop(id),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    await context.read<SettingsProvider>().setAipImageModel(choice);
  }
}

class _SheetOption extends StatelessWidget {
  const _SheetOption({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.subtitle,
  });
  final IconData icon;
  final String label;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            SizedBox(
              width: 24,
              child: Icon(icon, size: 20, color: cs.onSurface),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: TextStyle(fontSize: 15, color: cs.onSurface),
                  ),
                  if (subtitle != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        subtitle!,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurface.withValues(alpha: 0.55),
                        ),
                      ),
                    ),
                ],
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
