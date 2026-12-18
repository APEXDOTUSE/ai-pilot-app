// “同时问两个模型”的入口和提示（规则在 lib/aip/aip_compare.dart）：
//   - 输入框上方的“对比中：A + B ✕”；
//   - 输入栏模型按钮上的两个图标；
//   - 第一次打开时的费用提醒；
//   - 回答下方“对比”按钮点开的面板（让哪个模型也答这一句）；
//   - 长按发送键弹出的“这一句同时问 …”。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/providers/settings_provider.dart';
import '../../core/services/haptics.dart';
import '../../features/home/widgets/model_icon.dart';
import '../../features/model/widgets/model_select_sheet.dart'
    show showModelSelector;
import '../../icons/lucide_adapter.dart';
import '../../shared/widgets/ios_tactile.dart';
import '../../theme/app_font_weights.dart';
import '../../theme/app_semantic_colors.dart';
import '../aip_compare.dart';
import '../aip_config.dart';
import 'aip_compare_ui.dart' show aipCompareModelName;

/// 现在能选的模型，按面板上的顺序。
List<AipModelRef> aipCompareAvailableModels(SettingsProvider settings) => [
  for (final key in AipConfig.providerKeys)
    if (settings.providerConfigs[key]?.enabled ?? false)
      for (final id in settings.providerConfigs[key]!.enabledModels)
        (providerKey: key, modelId: id),
];

/// “常用”里的模型（主力 + 设为常用的 + 最近用过的）。
List<AipModelRef> aipComparePreferredModels(SettingsProvider settings) => [
  for (final key in settings.pinnedModels)
    if (key.contains('::'))
      (
        providerKey: key.substring(0, key.indexOf('::')),
        modelId: key.substring(key.indexOf('::') + 2),
      ),
];

/// 默认配哪个模型来对比（见 [AipCompare.suggestPartner]）。
AipModelRef? aipCompareSuggest(
  SettingsProvider settings,
  AipModelRef current,
) => AipCompare.suggestPartner(
  current: current,
  available: aipCompareAvailableModels(settings),
  preferred: aipComparePreferredModels(settings),
);

/// 标签 / 细条上用的短名字。
String aipCompareShortName(SettingsProvider? settings, AipModelRef model) =>
    AipCompare.shortName(model, aipCompareModelName(settings, model));

/// 两个模型的图标叠在一起（输入栏的模型按钮、细条开头）。
class AipComparePairIcon extends StatelessWidget {
  const AipComparePairIcon({
    super.key,
    required this.first,
    required this.second,
    this.size = 28,
  });
  final AipModelRef first;
  final AipModelRef second;

  /// 整个图标占的方框边长。
  final double size;

  @override
  Widget build(BuildContext context) {
    final each = size * 0.68;
    final ring = Theme.of(context).colorScheme.surface;
    return Semantics(
      label: '同时问两个模型',
      child: SizedBox(
        key: const ValueKey('aip-compare-pair-icon'),
        width: size,
        height: size,
        child: Stack(
          children: [
            Positioned(
              left: 0,
              top: 0,
              child: CurrentModelIcon(
                providerKey: first.providerKey,
                modelId: first.modelId,
                size: each,
                iconScale: .62,
              ),
            ),
            Positioned(
              right: 0,
              bottom: 0,
              // 一圈和背景同色的描边，把两个图标分开
              child: Container(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: ring, width: 1.5),
                ),
                child: CurrentModelIcon(
                  providerKey: second.providerKey,
                  modelId: second.modelId,
                  size: each,
                  iconScale: .62,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 输入框上方的一条：“对比中：Opus 5.5 + GPT 6.1 sol ✕”。点文字改模型，点 ✕ 关掉。
class AipCompareStrip extends StatelessWidget {
  const AipCompareStrip({
    super.key,
    required this.first,
    required this.second,
    required this.onClose,
    this.onTap,
  });
  final AipModelRef first;
  final AipModelRef second;
  final VoidCallback onClose;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final settings = context.watch<SettingsProvider?>();
    final text = AipCompare.stripText(
      aipCompareShortName(settings, first),
      aipCompareShortName(settings, second),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: DecoratedBox(
          key: const ValueKey('aip-compare-strip'),
          decoration: BoxDecoration(
            color: context.appColors.surfaceFill,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.4)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Semantics(
                  button: onTap != null,
                  label: '$text，点一下换模型',
                  excludeSemantics: true,
                  child: IosCardPress(
                    key: const ValueKey('aip-compare-strip-label'),
                    onTap: onTap,
                    haptics: false,
                    baseColor: Colors.transparent,
                    pressedBlendStrength: 0.10,
                    borderRadius: const BorderRadius.horizontal(
                      left: Radius.circular(999),
                    ),
                    padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AipComparePairIcon(
                          first: first,
                          second: second,
                          size: 24,
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            text,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: AppFontWeights.medium,
                              color: cs.onSurface.withValues(alpha: 0.85),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              IosIconButton(
                key: const ValueKey('aip-compare-strip-close'),
                icon: Lucide.X,
                size: 15,
                // 细条矮，按钮的点击区域单独撑到 40
                minSize: 40,
                semanticLabel: '关掉对比，只问一个模型',
                color: cs.onSurface.withValues(alpha: 0.6),
                onTap: () {
                  Haptics.light();
                  onClose();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 第一次打开对比时的说明（费用大约翻倍）。看过就不再弹，返回后记到设置里。
Future<void> showAipCompareCostNoticeOnce(BuildContext context) async {
  final settings = context.read<SettingsProvider>();
  if (settings.aipCompareCostNoticeShown) return;
  // 先记下再弹：记号立刻生效，落盘在后面慢慢做，不拖住这个提醒
  unawaited(settings.markAipCompareCostNoticeShown());
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      key: const ValueKey('aip-compare-cost-notice'),
      title: const Text(AipCompare.costNoticeTitle),
      content: const SingleChildScrollView(
        child: Text(AipCompare.costNoticeBody, style: TextStyle(height: 1.5)),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text(AipCompare.costNoticeOk),
        ),
      ],
    ),
  );
}

/// “对比”按钮：让哪个模型也答这一句。[exclude] 是这条回答下已经答过的模型。
/// 返回选中的模型；取消返回 null。
Future<AipModelRef?> showAipCompareSheet(
  BuildContext context, {
  required AipModelRef current,
  List<AipModelRef> exclude = const <AipModelRef>[],
}) => _showPickSheet(
  context,
  sheetKey: const ValueKey('aip-compare-sheet'),
  title: AipCompare.compareSheetTitle,
  hint: AipCompare.compareSheetHint,
  current: current,
  exclude: exclude,
  labelOf: (name) => name,
);

/// 长按发送键：这一句同时问哪个模型（只管这一句）。
Future<AipModelRef?> showAipSendCompareSheet(
  BuildContext context, {
  required AipModelRef current,
}) => _showPickSheet(
  context,
  sheetKey: const ValueKey('aip-send-compare-sheet'),
  title: null,
  hint: AipCompare.askAlsoHint,
  current: current,
  exclude: const <AipModelRef>[],
  labelOf: AipCompare.askAlsoLabel,
  maxChoices: 2,
);

Future<AipModelRef?> _showPickSheet(
  BuildContext context, {
  required Key sheetKey,
  required String? title,
  required String hint,
  required AipModelRef current,
  required List<AipModelRef> exclude,
  required String Function(String name) labelOf,
  int maxChoices = 4,
}) {
  final settings = context.read<SettingsProvider>();
  bool taken(AipModelRef m) =>
      AipCompare.same(m, current) || exclude.any((e) => AipCompare.same(e, m));
  final available = [
    for (final m in aipCompareAvailableModels(settings))
      if (!taken(m)) m,
  ];
  final suggested = AipCompare.suggestPartner(
    current: current,
    available: available,
    preferred: [
      for (final m in aipComparePreferredModels(settings))
        if (!taken(m)) m,
    ],
  );
  final choices = <AipModelRef>[
    ?suggested,
    for (final m in aipComparePreferredModels(settings))
      if (!taken(m) &&
          !AipCompare.same(m, suggested) &&
          available.any((a) => AipCompare.same(a, m)))
        m,
  ].take(maxChoices).toList();

  return showModalBottomSheet<AipModelRef>(
    context: context,
    isScrollControlled: true,
    backgroundColor: context.overlaySurface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      return SafeArea(
        top: false,
        child: Padding(
          key: sheetKey,
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: cs.onSurface.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              if (title != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 14, 8, 2),
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: AppFontWeights.semibold,
                      color: cs.onSurface,
                    ),
                  ),
                )
              else
                const SizedBox(height: 8),
              if (choices.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 12, 8, 4),
                  child: Text(
                    '没有别的可用模型',
                    style: TextStyle(
                      fontSize: 14,
                      color: cs.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                ),
              for (final (index, model) in choices.indexed)
                _PickRow(
                  key: ValueKey(
                    'aip-compare-pick-${model.providerKey}::${model.modelId}',
                  ),
                  model: model,
                  label: labelOf(aipCompareModelName(settings, model)),
                  recommended: index == 0 && title != null,
                  onTap: () {
                    Haptics.soft();
                    Navigator.of(ctx).pop(model);
                  },
                ),
              if (available.length > choices.length)
                _PickRow(
                  key: const ValueKey('aip-compare-pick-more'),
                  model: null,
                  label: title == null ? '选其他模型…' : '更多模型…',
                  onTap: () async {
                    final navigator = Navigator.of(ctx);
                    final picked = await showModelSelector(
                      ctx,
                      initialProviderKey: current.providerKey,
                      initialModelId: current.modelId,
                    );
                    if (picked == null || picked.isInherit) return;
                    final model = (
                      providerKey: picked.providerKey,
                      modelId: picked.modelId,
                    );
                    if (AipCompare.same(model, current)) return;
                    navigator.pop(model);
                  },
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 8, 2),
                child: Text(
                  hint,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: cs.onSurface.withValues(alpha: 0.55),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _PickRow extends StatelessWidget {
  const _PickRow({
    super.key,
    required this.model,
    required this.label,
    required this.onTap,
    this.recommended = false,
  });
  final AipModelRef? model;
  final String label;
  final VoidCallback onTap;
  final bool recommended;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final model = this.model;
    return Semantics(
      button: true,
      child: IosCardPress(
        onTap: onTap,
        haptics: false,
        baseColor: Colors.transparent,
        pressedBlendStrength: 0.10,
        borderRadius: BorderRadius.circular(14),
        padding: const EdgeInsets.fromLTRB(8, 9, 8, 9),
        child: Row(
          children: [
            if (model != null)
              CurrentModelIcon(
                providerKey: model.providerKey,
                modelId: model.modelId,
                size: 30,
                iconScale: .62,
              )
            else
              SizedBox(
                width: 30,
                height: 30,
                child: Icon(
                  Lucide.Ellipsis,
                  size: 18,
                  color: cs.onSurface.withValues(alpha: 0.6),
                ),
              ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: AppFontWeights.medium,
                  color: cs.onSurface,
                ),
              ),
            ),
            if (recommended)
              Text(
                '推荐',
                style: TextStyle(
                  fontSize: 12,
                  color: cs.primary,
                  fontWeight: AppFontWeights.semibold,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
