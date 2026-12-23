// AI Pilot（0.2.9）：对话里内置的生图工具 image_gen。
//
// 账号有 GPT 分组（GPT 服务商已启用、有密钥）时，聊天请求里声明 image_gen，
// 由模型自己决定何时调用；没有 GPT 分组时不声明。调用时用 GPT 那把专用密钥
// 调 /v1/images/generations（带参考图时走 /v1/images/edits，由 openai_images 决定）。
// 0.2.14：Grok 分组也能生图（grok-imagine-image*，网关 sub2api 同样走 OpenAI 兼容的
// /v1/images/generations，转发到 xAI，参数 size 会被换算成 resolution + aspect_ratio，
// 不支持 quality）。设置里可以选用哪个生图模型（settings.aipImageModel），没选或不在
// 清单里时按默认偏好：gpt-image-2.6-sunburst → gpt-image-2（和桌面版 Pilot Chat 一致）。
// 画好的图作为工具结果里的图片回给模型（模型能看到自己画的图），同时显示在对话里、
// 记进聊天记录，之后的轮次里还能当参考图接着改。
// 做法和桌面 Pilot Chat v2 的 DRAW_TOOL / pcgen 对齐（参数、画幅提示、默认模型、参考图规则）。
import 'dart:convert';

import '../core/models/chat_message.dart';
import '../core/models/message_part.dart';
import '../core/providers/settings_provider.dart';
import '../core/services/api/chat_api_service.dart';
import '../core/services/api/retry_policy.dart' show httpStatusFromError;
import '../core/services/api/stream/stream_chunk.dart';
import '../utils/mcp_structured_image.dart';
import 'aip_config.dart';
import 'aip_friendly_error.dart';

/// 发给生图接口的函数：默认走 ChatApiService（openai_images），测试里可以换成假的。
typedef AipImageGenSend =
    Stream<StreamChunk> Function(
      ProviderConfig gpt,
      String modelId,
      List<Map<String, dynamic>> messages, {
      List<String>? userImagePaths,
      Map<String, dynamic>? extraBody,
    });

abstract final class AipImageGen {
  static const String toolName = 'image_gen';

  /// 平台模型清单里有生图模型时优先用的模型（和桌面端 PREFERRED_IMAGE_MODEL 一致）。
  static const String preferredModel = 'gpt-image-2.6-sunburst';

  /// 没有 2.6-sunburst、或清单里没有生图模型时用的默认值（和桌面端 pcgen.DEFAULT_MODEL 一致）。
  static const String defaultModel = 'gpt-image-2';

  static const int maxRefs = 5;
  static const int maxPrompt = 4000;
  static const int maxN = 4;

  static const List<String> ratios = ['1:1', '3:2', '2:3', '16:9'];

  static const Map<String, String> _sizes = {
    '1:1': '1024x1024',
    '3:2': '1536x1024',
    '2:3': '1024x1536',
    '16:9': '3840x2160',
  };

  /// 画幅提示：只加在发给上游的描述后面（和桌面端 HINT 一致）。
  static const Map<String, String> _hints = {
    '1:1': '画面比例 1:1，正方形构图。',
    '3:2': '画面比例 3:2，横向构图，宽大于高。',
    '2:3': '画面比例 2:3，竖向构图，高大于宽。',
    '16:9': '画面比例 16:9，宽屏横向构图。',
  };

  static const List<String> qualities = ['auto', 'low', 'medium', 'high'];

  static const Map<String, dynamic> definition = {
    'type': 'function',
    'function': {
      'name': toolName,
      'description':
          '给用户画图或改图：用生图模型按描述生成图片，图片会直接显示在对话里，你会在工具结果里看到画出来的图，之后还能基于它继续改。'
          '用户想要图片（画一张、生成图片、改图、换背景、换风格、换衣服、海报、头像、插画、壁纸、配图等）时使用；'
          '用户只是要文字描述、提示词，或在讨论图片时不要用。'
          'prompt 写成完整、具体的画面描述（主体、环境、光线、角度、风格），用用户的语言；改图时写清楚要改什么、保留什么。'
          '用户说“把上一张/刚才那张改成…”时，把上一张放进 refs，prompt 写改动后的完整画面。',
      'parameters': {
        'type': 'object',
        'properties': {
          'prompt': {
            'type': 'string',
            'description': '完整的画面描述；改图时写清楚要改什么、保留什么',
          },
          'aspect_ratio': {
            'type': 'string',
            'enum': ratios,
            'description':
                '画幅：方 1:1、横 3:2、竖 2:3、宽屏 16:9。用户没说就按内容选；改图时和原图保持一致',
          },
          'quality': {
            'type': 'string',
            'enum': qualities,
            'description': '画质：auto 自动、low 低、medium 中、high 高。用户没说就 auto',
          },
          'n': {
            'type': 'integer',
            'minimum': 1,
            'maximum': maxN,
            'description': '张数，用户没说就 1',
          },
          'refs': {
            'type': 'array',
            'items': {'type': 'string'},
            'description':
                '参考图（可选），用来基于对话里已有的图改图，或保持人物、风格一致：'
                '["last"] 表示对话里最近一张图（上一张画成的图；还没画过就是用户最近发的图）；'
                '"last_user" 表示用户最近一次发的图；也可以写工具结果里给出的图片编号，如 "gen:toolu_xxx:0"。画新图时不要传',
          },
        },
        'required': ['prompt'],
      },
    },
  };

  /// 账号的 GPT 分组（能生图）：GPT 服务商已启用且有密钥。没有就返回 null。
  static ProviderConfig? gptConfig(SettingsProvider settings) {
    final cfg = settings.getProviderConfig(AipConfig.gptProviderKey);
    if (!cfg.enabled || cfg.apiKey.trim().isEmpty) return null;
    return cfg;
  }

  /// 账号的 Grok 分组（能生图）：Grok 服务商已启用且有密钥。没有就返回 null。
  static ProviderConfig? grokConfig(SettingsProvider settings) {
    final cfg = settings.getProviderConfig(AipConfig.grokProviderKey);
    if (!cfg.enabled || cfg.apiKey.trim().isEmpty) return null;
    return cfg;
  }

  /// 这次聊天要不要声明 image_gen：有 GPT 分组，或 Grok 分组里有生图模型。
  static Map<String, dynamic>? toolDefinitionFor(SettingsProvider settings) {
    return _hasImageProvider(settings) ? definition : null;
  }

  static bool _hasImageProvider(SettingsProvider settings) =>
      gptConfig(settings) != null || _grokImageModels(settings).isNotEmpty;

  static List<String> _grokImageModels(SettingsProvider settings) {
    final grok = grokConfig(settings);
    if (grok == null) return const <String>[];
    return [
      for (final id in imageModelsIn(grok))
        if (_isGrokImageModel(id)) id,
    ];
  }

  static String _tail(String id) {
    final t = id.trim();
    final slash = t.lastIndexOf('/');
    return slash >= 0 ? t.substring(slash + 1) : t;
  }

  static bool _isGrokImageModel(String id) =>
      _grokImageModelId.hasMatch(_tail(id));

  static final RegExp _gptImageModelId = RegExp(
    r'^(?:gpt-image|chatgpt-image|dall-e)',
    caseSensitive: false,
  );

  /// Grok 生图模型：grok-imagine-image*（grok-imagine-video* 是视频，不算）。
  static final RegExp _grokImageModelId = RegExp(
    r'^grok-imagine-image(?:[-_.]|$)',
    caseSensitive: false,
  );

  /// 某个服务商配置里能用来生图的模型（GPT：gpt-image-* / chatgpt-image-* / dall-e-*；
  /// Grok：grok-imagine-image*），保持清单顺序、去重。
  static List<String> imageModelsIn(ProviderConfig cfg) {
    final out = <String>[];
    for (final raw in cfg.models) {
      final id = raw.trim();
      if (id.isEmpty) continue;
      if (!_gptImageModelId.hasMatch(_tail(id)) && !_isGrokImageModel(id)) {
        continue;
      }
      if (!out.contains(id)) out.add(id);
    }
    return out;
  }

  /// 设置里“生图模型”可选的模型：GPT 的生图模型在前，Grok 的生图模型在后。
  static List<String> availableModels(SettingsProvider settings) {
    final out = <String>[];
    final gpt = gptConfig(settings);
    if (gpt != null) {
      for (final id in imageModelsIn(gpt)) {
        if (!out.contains(id)) out.add(id);
      }
    }
    for (final id in _grokImageModels(settings)) {
      if (!out.contains(id)) out.add(id);
    }
    return out;
  }

  /// 默认偏好（和桌面版 pickDefImage 一致）：清单里有 gpt-image-2.6-sunburst 用它，
  /// 否则有 gpt-image-2 用它，再否则取第一个；清单里没有生图模型就退回 gpt-image-2。
  static String pickDefaultModel(List<String> ids) {
    if (ids.isEmpty) return defaultModel;
    if (ids.contains(preferredModel)) return preferredModel;
    if (ids.contains(defaultModel)) return defaultModel;
    return ids.first;
  }

  /// 生图模型：GPT 模型清单里的 gpt-image-* / dall-e-*，按默认偏好顺序选。
  static String modelFor(ProviderConfig gpt) {
    return pickDefaultModel([
      for (final id in imageModelsIn(gpt))
        if (!_isGrokImageModel(id)) id,
    ]);
  }

  /// 这次 image_gen 实际用哪个模型：用户在设置里选的模型在清单里就用它；
  /// 没选或已不在清单里，按默认偏好（2.6-sunburst → 2）回退。
  static String resolveModel(SettingsProvider settings) {
    final available = availableModels(settings);
    final saved = settings.aipImageModel.trim();
    if (saved.isNotEmpty && available.contains(saved)) return saved;
    final gpt = gptConfig(settings);
    if (gpt != null) return modelFor(gpt);
    final grokIds = _grokImageModels(settings);
    if (grokIds.isNotEmpty) return grokIds.first;
    return defaultModel;
  }

  /// 模型属于哪个服务商的配置：Grok 的生图模型用 Grok 分组，其余用 GPT 分组。
  static ProviderConfig? _providerForModel(
    SettingsProvider settings,
    String model,
  ) {
    return _isGrokImageModel(model)
        ? grokConfig(settings)
        : gptConfig(settings);
  }

  /// 画质：不认识的或这个模型不支持的退回（和桌面端 caps 一致：认识的模型四档都有，别的没有 low）。
  static String qualityFor(String model, String? requested) {
    final q = (requested ?? '').trim().toLowerCase();
    if (!qualities.contains(q)) return 'auto';
    final known = RegExp(r'^gpt-image-2(?:\.[56])?').hasMatch(model);
    if (known || q != 'low') return q;
    return 'high';
  }

  /// 发给上游的描述：原话 + 画幅提示（原话不改）。
  static String buildPrompt(String prompt, String ratio) {
    final hint = _hints[ratio] ?? '';
    return hint.isEmpty ? prompt : '$prompt\n\n$hint';
  }

  static String ratioFor(Object? raw) {
    final value = (raw ?? '').toString().trim();
    return ratios.contains(value) ? value : '1:1';
  }

  static int countFor(Object? raw) {
    final value = raw is num
        ? raw.round()
        : int.tryParse((raw ?? '').toString().trim()) ?? 1;
    return value.clamp(1, maxN);
  }

  /// 解析模型给的 refs：只认这个对话里的图（用户发的附件 + 之前 image_gen 画成的），
  /// 不让它指到别处。认得：`last`、`last_user`、`gen:<id>` / `gen:<id>:<序号>`。
  /// 出错时抛 FormatException（message 是给模型看的原因）。
  static List<String> resolveRefs(List<String> raw, List<ChatMessage> messages) {
    final list = [
      for (final item in raw)
        if (item.trim().isNotEmpty) item.trim(),
    ];
    if (list.length > maxRefs) {
      throw const FormatException('参考图最多 $maxRefs 张。');
    }
    final lastUser = <String>[];
    var last = '';
    final generated = <String, List<String>>{};
    for (final message in messages) {
      if (message.role == 'user') {
        final images = _userImages(message);
        if (images.isNotEmpty) {
          lastUser
            ..clear()
            ..addAll(images);
          last = images.last;
        }
      } else if (message.role == 'assistant') {
        for (final part in message.parts) {
          if (part is! ToolCallPart) continue;
          final entry = _generatedEntry(part);
          if (entry == null) continue;
          generated[entry.$1] = entry.$2;
          last = entry.$2.last;
        }
      }
    }
    final out = <String>[];
    void push(String uri) {
      if (uri.isNotEmpty && !out.contains(uri)) out.add(uri);
    }

    for (final ref in list) {
      if (ref == 'last') {
        if (last.isEmpty) {
          throw const FormatException('对话里还没有可以当参考图的图。');
        }
        push(last);
      } else if (ref == 'last_user') {
        if (lastUser.isEmpty) {
          throw const FormatException('用户还没有发过图。');
        }
        for (final uri in lastUser) {
          push(uri);
        }
      } else {
        final match = RegExp(r'^gen:([\w-]{1,100})(?::(\d+))?$').firstMatch(ref);
        final uris = match == null ? null : generated[match[1]];
        final short = ref.length > 60 ? ref.substring(0, 60) : ref;
        if (uris == null) {
          throw FormatException('找不到参考图“$short”。');
        }
        final indexText = match![2];
        if (indexText == null) {
          for (final uri in uris) {
            push(uri);
          }
        } else {
          final index = int.tryParse(indexText) ?? uris.length;
          if (index < 0 || index >= uris.length) {
            throw FormatException('找不到参考图“$short”。');
          }
          push(uris[index]);
        }
      }
      if (out.length > maxRefs) {
        throw const FormatException('参考图最多 $maxRefs 张。');
      }
    }
    return out;
  }

  static List<String> _userImages(ChatMessage message) => [
    for (final part in message.parts)
      if (part is ImagePart && !part.unavailable && part.uri.trim().isNotEmpty)
        part.uri.trim()
      else if (part is FilePart &&
          !part.unavailable &&
          part.uri.trim().isNotEmpty &&
          (part.mime ?? '').toLowerCase().startsWith('image/'))
        part.uri.trim(),
  ];

  /// 之前 image_gen 画成的图：toolCallId → 图片地址列表。
  static (String, List<String>)? _generatedEntry(ToolCallPart part) {
    try {
      final decoded = jsonDecode(part.payloadJson);
      if (decoded is! Map) return null;
      if (decoded['name'] != toolName) return null;
      final id = (decoded['id'] ?? '').toString().trim();
      if (id.isEmpty) return null;
      final rawMetadata = decoded['metadata'];
      final metadata = rawMetadata is Map
          ? rawMetadata.cast<String, dynamic>()
          : null;
      final uris = mcpResultImageUris(readMcpResultMetadata(metadata));
      if (uris.isEmpty) return null;
      return (id, uris);
    } on FormatException {
      return null;
    }
  }

  /// 工具调用入口：返回给模型的结果（成功时是 ClientToolResult，带图片；失败时是给模型看的说明）。
  static Future<Object?> run({
    required SettingsProvider settings,
    required Map<String, dynamic> args,
    List<ChatMessage> messages = const [],
    String? toolCallId,
    AipImageGenSend? send,
  }) async {
    if (!_hasImageProvider(settings)) {
      return '图没有画成：账号没有可用的生图分组（GPT / Grok），不能生图。简短告诉用户需要 GPT 或 Grok 分组，不要再调用这个工具。';
    }
    var prompt = (args['prompt'] ?? '').toString().trim();
    if (prompt.isEmpty) {
      return '图没有画成：prompt 不能为空。写清楚要画什么后再调用一次。';
    }
    if (prompt.length > maxPrompt) prompt = prompt.substring(0, maxPrompt);
    final ratio = ratioFor(args['aspect_ratio']);
    final model = resolveModel(settings);
    final provider = _providerForModel(settings, model);
    if (provider == null) {
      return '图没有画成：账号没有可用的生图分组（GPT / Grok），不能生图。简短告诉用户需要 GPT 或 Grok 分组，不要再调用这个工具。';
    }
    final isGrok = _isGrokImageModel(model);
    final quality = qualityFor(model, (args['quality'] ?? '').toString());
    final n = countFor(args['n']);
    final rawRefs = args['refs'];
    final refList = rawRefs is List
        ? [
            for (final item in rawRefs)
              if (item is String) item,
          ]
        : const <String>[];
    List<String> refs;
    try {
      refs = resolveRefs(refList, messages);
    } on FormatException catch (e) {
      return '图没有画成：${e.message} refs 可以写 "last"（最近一张图）、"last_user"（用户最近发的图），'
          '或工具结果里给出的图片编号（gen:<id>:<序号>）；画新图时不要传 refs。改对后再调用一次。';
    }
    final fullPrompt = buildPrompt(prompt, ratio);
    final body = <String, dynamic>{
      'n': n,
      'size': _sizes[ratio],
      // Grok Imagine 没有 quality 参数（网关原样转发给 xAI，多带可能被拒）
      if (!isGrok) 'quality': quality,
    };
    final uris = <String>[];
    try {
      final stream = (send ?? _send)(provider, model, [
        {'role': 'user', 'content': fullPrompt},
      ], userImagePaths: refs.isEmpty ? null : refs, extraBody: body);
      await for (final chunk in stream) {
        if (chunk is ImageSnapshot && chunk.data.trim().isNotEmpty) {
          uris.add(chunk.data.trim());
        }
      }
    } catch (e) {
      return failureText(e);
    }
    if (uris.isEmpty) {
      return '图没有画成：平台没有返回图片。不要再原样重试，简短告诉用户没画成。';
    }
    final id = (toolCallId?.trim().isNotEmpty ?? false)
        ? toolCallId!.trim()
        : 'gen_${DateTime.now().microsecondsSinceEpoch}';
    final ids = [for (var i = 0; i < uris.length; i++) 'gen:$id:$i'];
    final text =
        '已生成 ${uris.length} 张图，已显示在对话里，图片在下面，你能看到画出来的样子。'
        '图片编号：${ids.join('、')}。之后用户想基于它改图时，在 refs 里写 "last" 或这些编号'
        '（例如 ["${ids.first}"]）。'
        '${refs.isEmpty ? '' : '（这次用了 ${refs.length} 张参考图）'}';
    final content =
        '$text\n${[for (final uri in uris) '![](${encodeMarkdownImageDestination(uri)})'].join('\n')}';
    return ClientToolResult(
      content,
      metadata: {kMcpResultMetadataKey: mcpResultMetadata(uris)},
    );
  }

  static Stream<StreamChunk> _send(
    ProviderConfig provider,
    String modelId,
    List<Map<String, dynamic>> messages, {
    List<String>? userImagePaths,
    Map<String, dynamic>? extraBody,
  }) {
    return ChatApiService.sendMessageStream(
      config: provider,
      modelId: modelId,
      messages: messages,
      userImagePaths: userImagePaths,
      extraBody: extraBody,
      stream: false,
      allowImagesApiRouting: true,
    );
  }

  /// 生图失败时给模型看的说明（和桌面端 submitDraw 的引导一致）。
  static String failureText(Object error) {
    final raw = error.toString();
    final friendly = AipFriendlyErrors.classify(error);
    final status = httpStatusFromError(error);
    if (friendly?.kind == AipFriendlyKind.balance) {
      return '图没有画成：账号余额不足，不能再画。不要再调用这个工具，简短告诉用户。';
    }
    if (friendly?.kind == AipFriendlyKind.invalidKey) {
      return '图没有画成：密钥不能用了。不要再调用这个工具，简短告诉用户。';
    }
    if (friendly?.kind == AipFriendlyKind.network) {
      return '图没有画成：连不上平台。简短告诉用户网络好了以后再试。';
    }
    if (_moderation.hasMatch(raw)) {
      return '图没有画成：这段描述没有通过内容审核。换个说法再调用一次（不要原样重试），或者简短告诉用户换个说法。';
    }
    if (status == 403 || status == 404 || _notAvailable.hasMatch(raw)) {
      return '图没有画成：这个账号现在不能生图。不要再调用这个工具，简短告诉用户需要 GPT 或 Grok 分组。';
    }
    if (status == 429) {
      return '图没有画成：请求太频繁。可以稍后再调用一次，或者告诉用户稍后再试。';
    }
    if (status != null && status >= 500) {
      return '图没有画成：平台暂时忙不过来。可以稍后再调用一次，或者告诉用户稍后再试。';
    }
    return '图没有画成：平台没有接受这次请求。不要再原样重试，简短告诉用户没画成。';
  }

  static final RegExp _moderation = RegExp(
    r'moderation|safety|content.?policy|rejected by|sensitive|not allowed by our',
    caseSensitive: false,
  );

  static final RegExp _notAvailable = RegExp(
    r'group|dispatch|no available (channel|account)|model[^.]{0,40}(not (found|exist|support)|does not exist|unsupported)',
    caseSensitive: false,
  );
}
