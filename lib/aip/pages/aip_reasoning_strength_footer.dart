// AI Pilot（0.2.10）：标题栏「模型名 · 强度 ▾」点开的面板底部一栏——思考强度。
//
// 一排：关 / 低 / 中 / 高（当前模型不支持的档位变灰、点不了），后面跟着这个模型
// 支持的其它档位（极高 / 最大）；当前档位不在其中时（如 自动）补在最后。
// 下面一句说明当前档位。
// 点一档就记住（按模型记忆，和原来的推理强度面板同一套），然后收起面板。
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/models/assistant.dart';
import '../../core/models/model_spec.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/services/api/reasoning/reasoning_level_options.dart';
import '../../core/services/haptics.dart';
import '../../core/services/model_spec/model_spec_resolver.dart';
import '../../features/chat/widgets/reasoning_level_sheet.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/widgets/ios_tactile.dart';
import '../../theme/app_font_weights.dart';

class AipReasoningStrengthFooter extends StatelessWidget {
  const AipReasoningStrengthFooter({
    super.key,
    required this.providerKey,
    required this.modelId,
    this.assistant,
  });

  final String providerKey;
  final String modelId;
  final Assistant? assistant;

  static ReasoningLevelRow? _rowFor(
    ReasoningLevelPickerSnapshot snapshot,
    ReasoningLevel level,
  ) {
    for (final row in snapshot.rows) {
      if (level == ReasoningLevel.off &&
          row.kind == ReasoningLevelRowKind.off) {
        return row;
      }
      if (level != ReasoningLevel.off &&
          row.kind == ReasoningLevelRowKind.level &&
          row.level == level) {
        return row;
      }
    }
    return null;
  }

  Future<void> _select(
    BuildContext context,
    SettingsProvider settings,
    ProviderConfig config,
    ReasoningLevelRow row,
  ) async {
    final request = row.request;
    if (request == null) return;
    Haptics.soft();
    await commitReasoningChoice(settings, config, modelId, assistant, request);
    if (context.mounted) {
      Navigator.of(context).maybePop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final settings = context.watch<SettingsProvider>();
    final config = settings.getProviderConfig(providerKey);
    final spec = ModelSpecResolver.instance.spec(config, modelId);
    final divider = BorderSide(color: cs.onSurface.withValues(alpha: 0.08));

    final Widget body;
    if (!spec.supportsReasoning) {
      body = Row(
        children: [
          const _FooterTitle(),
          const Spacer(),
          Flexible(
            child: Text(
              l10n.reasoningLevelNoReasoning,
              key: const ValueKey('aip-strength-unsupported'),
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.55),
              ),
            ),
          ),
        ],
      );
    } else {
      final snapshot = buildReasoningLevelPickerSnapshot(
        settings: settings,
        config: config,
        modelId: modelId,
        spec: spec,
        assistant: assistant,
      );
      final effective = snapshot.effectiveLevel;
      // 关 + 这个模型支持的全部档位（如 Claude 是 低 / 中 / 高 / 极高，有的还有 最大）；
      // 当前档位不在其中（如 自动）时补在后面。不能只列 关 / 低 / 中 / 高 四档——
      // 那样从“极高”选到“中”之后，“极高”就消失了，回不去。
      final supported = <ReasoningLevel>[
        for (final row in snapshot.rows)
          if (row.kind == ReasoningLevelRowKind.level && row.level != null)
            row.level!,
      ];
      final levels = <ReasoningLevel>[
        ReasoningLevel.off,
        ...supported,
        if (effective != ReasoningLevel.off && !supported.contains(effective))
          effective,
      ];
      body = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _FooterTitle(),
          const SizedBox(height: 10),
          Row(
            spacing: 8,
            children: [
              for (final level in levels)
                Expanded(
                  child: _StrengthChip(
                    level: level,
                    row: _rowFor(snapshot, level),
                    selected:
                        _rowFor(snapshot, level) != null &&
                        snapshot.isSelected(_rowFor(snapshot, level)!),
                    onTap: (row) => _select(context, settings, config, row),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            reasoningLevelEffortSubtitle(l10n, effective),
            key: const ValueKey('aip-strength-desc'),
            style: TextStyle(
              fontSize: 12,
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ],
      );
    }

    return Container(
      key: const ValueKey('aip-strength-footer'),
      decoration: BoxDecoration(border: Border(top: divider)),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: body,
    );
  }
}

class _FooterTitle extends StatelessWidget {
  const _FooterTitle();

  @override
  Widget build(BuildContext context) {
    return Text(
      '思考强度',
      style: TextStyle(
        fontSize: 14,
        fontWeight: AppFontWeights.semibold,
        color: Theme.of(context).colorScheme.onSurface,
      ),
    );
  }
}

class _StrengthChip extends StatelessWidget {
  const _StrengthChip({
    required this.level,
    required this.row,
    required this.selected,
    required this.onTap,
  });

  final ReasoningLevel level;
  final ReasoningLevelRow? row;
  final bool selected;
  final void Function(ReasoningLevelRow row) onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final enabled = row != null;
    final color = !enabled
        ? cs.onSurface.withValues(alpha: 0.3)
        : selected
        ? cs.primary
        : cs.onSurface.withValues(alpha: 0.78);
    return IosCardPress(
      key: ValueKey('aip-strength-${level.name}'),
      borderRadius: BorderRadius.circular(12),
      baseColor: selected
          ? cs.primary.withValues(alpha: 0.12)
          : cs.onSurface.withValues(alpha: 0.05),
      border: selected
          ? Border.all(color: cs.primary.withValues(alpha: 0.55), width: 1)
          : Border.all(color: cs.onSurface.withValues(alpha: 0.08), width: 1),
      padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
      onTap: enabled ? () => onTap(row!) : null,
      child: Center(
        child: Text(
          reasoningLevelLabel(l10n, level),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 14,
            fontWeight: selected ? AppFontWeights.semibold : AppFontWeights.medium,
            color: color,
          ),
        ),
      ),
    );
  }
}
