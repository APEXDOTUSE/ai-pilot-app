// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-20. See MODIFICATIONS.md.
import '../../../../aip/aip_config.dart';
import '../../../models/assistant.dart';
import '../../../models/model_spec.dart';
import '../../../providers/settings_provider.dart';
import '../../model_spec/model_spec_resolver.dart';
import 'reasoning_dialects.dart';

ReasoningRequest selectReasoningRequest({
  required SettingsProvider settings,
  required ProviderConfig config,
  required String modelId,
  Assistant? assistant,
}) {
  return settings.reasoningChoiceFor(config.id, modelId) ??
      inheritedReasoningRequest(config, modelId, assistant);
}

ReasoningRequest inheritedReasoningRequest(
  ProviderConfig config,
  String modelId,
  Assistant? assistant,
) {
  if (assistant?.reasoning != null) return assistant!.reasoning!;
  final profile = ModelSpecResolver.instance.spec(config, modelId).reasoning;
  if (AipConfig.isOurProvider(config.id)) {
    final preferred = aipDefaultReasoningLevel(profile.levels);
    if (preferred != null) return ReasoningRequest(preferred);
  }
  return ReasoningRequest(profile.defaultLevel);
}

/// AI Pilot（0.2.4）：我们两个服务商的模型默认用 xhigh；不支持 xhigh 的退到它支持的
/// 最高一档（high → medium → low → minimal）。只决定“没选过时”的默认，用户自己选过的
/// （按模型记住的选择、助手里设的）都不动。一档都没有（只能开 / 关）的返回 null，用上游默认。
ReasoningLevel? aipDefaultReasoningLevel(List<ReasoningLevel> levels) {
  const ladder = <ReasoningLevel>[
    ReasoningLevel.xhigh,
    ReasoningLevel.high,
    ReasoningLevel.medium,
    ReasoningLevel.low,
    ReasoningLevel.minimal,
  ];
  for (final level in ladder) {
    if (levels.contains(level)) return level;
  }
  return null;
}

ReasoningResolution effectiveReasoning({
  required SettingsProvider settings,
  required ProviderConfig config,
  required String modelId,
  Assistant? assistant,
}) {
  final spec = ModelSpecResolver.instance.spec(config, modelId);
  return resolveReasoning(
    spec,
    selectReasoningRequest(
      settings: settings,
      config: config,
      modelId: modelId,
      assistant: assistant,
    ),
  );
}
