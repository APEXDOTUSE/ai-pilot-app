import 'package:flutter/material.dart';

import '../../core/providers/settings_provider.dart';
import '../../core/services/api/chat_api_service.dart';
import '../../icons/lucide_adapter.dart';
import '../aip_compare.dart';
import '../aip_config.dart';

final _imageIntent = RegExp(
  r'^(?:请|麻烦|帮我|给我|你|能不能|可以|再|直接|为我|一下|\s)*(?:画(?:一|个|张|幅|出|只)|生图|(?:生成|制作|绘制|画|做|来)[^，。！？\n]{0,24}(?:图片|图像|插画|照片|海报|壁纸|头像|张图|幅图|个图)|(?:generate|draw|create) (?:an? )?(?:image|picture|photo|illustration)\b)',
  caseSensitive: false,
);

bool isAipImageRequest(String text) {
  final prompt = text.trimLeft();
  return _imageIntent.hasMatch(prompt) &&
      !RegExp(
        r'提示词|代码|教程|怎么|为什么|不要生图|不需要生图|svg|prompt',
        caseSensitive: false,
      ).hasMatch(prompt);
}

AipModelRef? aipImageTarget(
  SettingsProvider settings,
  String? provider,
  String? model,
  AipModelRef? partner,
) {
  bool usesImages(String key, String id) =>
      ChatApiService.supportsOpenAIImagesApiRouting(
        settings.getProviderConfig(key),
        id,
      );
  if (provider == null ||
      model == null ||
      !AipConfig.isOurProvider(provider) ||
      usesImages(provider, model) ||
      (partner != null && usesImages(partner.providerKey, partner.modelId))) {
    return null;
  }
  const key = AipConfig.gptProviderKey;
  final config = settings.providerConfigs[key];
  if (config == null || !config.enabled) return null;
  final ids = config.enabledModels.where((id) => usesImages(key, id)).toList();
  if (ids.isEmpty) return null;
  final id = ids.firstWhere(
    (id) => RegExp(r'image[-_ ]?2\.6', caseSensitive: false).hasMatch(id),
    orElse: () => ids.first,
  );
  return (providerKey: key, modelId: id);
}

Future<bool?> confirmAipImageRequest(
  BuildContext context,
  AipModelRef target, {
  required bool comparing,
}) {
  return showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      icon: const Icon(Lucide.Image),
      title: const Text('这次要生成图片吗？'),
      content: Text(
        '本次只调用 ${target.modelId}，按生图计费。'
        '${comparing ? '下一条仍用原来的两个模型对比。' : '下一条仍用当前聊天模型。'}',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(comparing ? '继续对比' : '继续聊天'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('生成图片'),
        ),
      ],
    ),
  );
}
