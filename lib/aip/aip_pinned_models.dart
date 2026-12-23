// 模型选择面板顶部的“常用”一组，以及模型的友好名称。
//
// “常用” = 主力模型（按下面的默认名单，或平台下发的名单） + 用户自己设为常用的，
// 后面再跟最近用过的最多 3 个（去重）。网关模型清单里没有的不显示。
// 用户长按某个模型可以“设为常用 / 取消常用”，保存在本机，优先于默认名单。
import 'aip_config.dart';
import 'aip_session.dart';

abstract final class AipPinnedModels {
  /// 默认的主力模型，按显示顺序。每一项是一组候选，取清单里有的第一个
  /// （例如 Fable 有 5.1 就用 5.1，没有再看 5）。**主力模型名单只在这里改。**
  static const List<List<String>> defaultSlots = [
    ['claude-opus-5-5'],
    ['claude-sonnet-5-5'],
    ['gpt-6.1-sol'],
    ['grok-4.7'],
    ['claude-fable-5-1', 'claude-fable-5'],
  ];

  /// “最近用过”最多显示几个。
  static const int maxRecents = 3;

  /// 平台下发的主力模型名单（心跳响应里可选的 `models.pinned`，模型 ID 的数组）。
  /// 为空表示平台没下发，用 [defaultSlots]。由 aip_telemetry.dart 写入。
  static List<String>? platformPinned;

  static String keyOf(String provider, String modelId) => '$provider::$modelId';

  static String providerOf(String modelId) => isClaudeModelId(modelId)
      ? AipConfig.claudeProviderKey
      : isGrokModelId(modelId)
      ? AipConfig.grokProviderKey
      : AipConfig.gptProviderKey;

  /// 平台下发的名单是否可用：最多 12 个、每个是合法的模型 ID。
  static List<String>? parsePlatformList(Object? raw) {
    if (raw is! List) return null;
    final out = <String>[];
    for (final e in raw) {
      if (e is! String) continue;
      final id = e.trim();
      if (!RegExp(r'^[A-Za-z0-9._:\-]{1,80}$').hasMatch(id)) continue;
      // 形如密钥的不要
      if (RegExp(r'^sk-[A-Za-z0-9_-]{20,}').hasMatch(id)) continue;
      if (!out.contains(id)) out.add(id);
      if (out.length >= 12) break;
    }
    return out.isEmpty ? null : out;
  }

  /// 默认（或平台下发）的主力模型里，当前清单里有的那些，按顺序。
  /// [available]：服务商 → 可用的模型 ID。
  static List<String> defaultKeys(Map<String, List<String>> available) {
    bool has(String id) => available[providerOf(id)]?.contains(id) ?? false;
    final out = <String>[];
    final platform = platformPinned;
    if (platform != null && platform.isNotEmpty) {
      for (final id in platform) {
        if (has(id)) out.add(keyOf(providerOf(id), id));
      }
      // 平台给的名单在这台手机上一个都用不了（例如只登录了 GPT）：退回默认名单
      if (out.isNotEmpty) return out;
    }
    for (final slot in defaultSlots) {
      for (final id in slot) {
        if (has(id)) {
          out.add(keyOf(providerOf(id), id));
          break;
        }
      }
    }
    return out;
  }

  static bool _available(Map<String, List<String>> available, String key) {
    final i = key.indexOf('::');
    if (i <= 0) return false;
    return available[key.substring(0, i)]?.contains(key.substring(i + 2)) ??
        false;
  }

  /// 用户看来“是常用”的模型（不含最近用过的），按顺序：主力在前，用户加的在后。
  static List<String> pinnedKeys({
    required Map<String, List<String>> available,
    required List<String> added,
    required Set<String> removed,
  }) {
    final out = <String>[
      for (final k in defaultKeys(available))
        if (!removed.contains(k)) k,
    ];
    for (final k in added) {
      if (!out.contains(k) && _available(available, k)) out.add(k);
    }
    return out;
  }

  /// “常用”一组里显示的全部模型：常用的，再跟最近用过的最多 [maxRecents] 个。
  static List<String> sectionKeys({
    required Map<String, List<String>> available,
    required List<String> added,
    required Set<String> removed,
    required List<String> recents,
  }) {
    final out = pinnedKeys(
      available: available,
      added: added,
      removed: removed,
    );
    var n = 0;
    for (final k in recents) {
      if (n >= maxRecents) break;
      if (out.contains(k) || !_available(available, k)) continue;
      out.add(k);
      n++;
    }
    return out;
  }
}

/// 模型的友好名称：claude-opus-5-5 → Claude Opus 5.5，gpt-6.1-sol → GPT 6.1 sol，
/// gpt-image-2 → GPT Image 2，dall-e-3 → DALL-E 3，grok-4.7 → Grok 4.7，
/// grok-build-0.1 → Grok Build 0.1。认不出来的原样返回。
String aipModelDisplayName(String id) {
  // 0.2.14：平台偶尔会带服务商前缀（anthropic/claude-opus-5-6、openai/gpt-image-2）：按最后一段认。
  final raw = id.trim().split('/').last;
  final lower = raw.toLowerCase();
  String suffixOf(String s) => s
      .split('-')
      .where((p) => p.isNotEmpty)
      .map((p) => p == 'codex' ? 'Codex' : p)
      .join(' ');

  // 0.2.14：GPT 生图模型。
  //   gpt-image-2 → GPT Image 2，gpt-image-1-mini → GPT Image 1 mini
  final gptImage = RegExp(
    r'^gpt-image-(\d+(?:\.\d+)?[a-z]?)((?:-[a-z0-9.]+)*)$',
  ).firstMatch(lower);
  if (gptImage != null) {
    final suffix = suffixOf(gptImage.group(2)!);
    return 'GPT Image ${gptImage.group(1)}${suffix.isEmpty ? '' : ' $suffix'}';
  }
  //   chatgpt-image-latest → ChatGPT Image latest
  final chatgptImage = RegExp(
    r'^chatgpt-image-([a-z0-9.]+)((?:-[a-z0-9.]+)*)$',
  ).firstMatch(lower);
  if (chatgptImage != null) {
    final suffix = suffixOf(chatgptImage.group(2)!);
    return 'ChatGPT Image ${chatgptImage.group(1)}'
        '${suffix.isEmpty ? '' : ' $suffix'}';
  }
  //   dall-e-3 → DALL-E 3
  final dallE = RegExp(
    r'^dall-e-(\d+(?:\.\d+)?)((?:-[a-z0-9.]+)*)$',
  ).firstMatch(lower);
  if (dallE != null) {
    final suffix = suffixOf(dallE.group(2)!);
    return 'DALL-E ${dallE.group(1)}${suffix.isEmpty ? '' : ' $suffix'}';
  }

  // claude-<系列>[-<主版本>[-<次版本>][-<8 位日期>][-<后缀>]]
  // 次版本可以用 - 或 . 分隔（claude-opus-5-6 / claude-opus-5.6）。
  final claude = RegExp(
    r'^claude-([a-z]+)(?:-(\d{1,2})(?:[-.](\d{1,2}))?)?(?:-(\d{8}))?(?:-([a-z][a-z0-9]*))?$',
  ).firstMatch(lower);
  if (claude != null) {
    final family = claude.group(1)!;
    final name = family[0].toUpperCase() + family.substring(1);
    final major = claude.group(2);
    final minor = claude.group(3);
    final suffix = claude.group(5);
    final version = major == null
        ? ''
        : ' $major${minor == null ? '' : '.$minor'}';
    return 'Claude $name$version${suffix == null ? '' : ' $suffix'}';
  }

  // 旧写法：claude-3-5-sonnet-20241022 → Claude Sonnet 3.5
  final claudeOld = RegExp(
    r'^claude-(\d)(?:[-.](\d))?-([a-z]+)(?:-(\d{8}))?$',
  ).firstMatch(lower);
  if (claudeOld != null) {
    final family = claudeOld.group(3)!;
    final name = family[0].toUpperCase() + family.substring(1);
    final minor = claudeOld.group(2);
    return 'Claude $name ${claudeOld.group(1)}${minor == null ? '' : '.$minor'}';
  }

  // claude-2.1 → Claude 2.1
  final claudeBare = RegExp(r'^claude-(\d+(?:\.\d+)?)$').firstMatch(lower);
  if (claudeBare != null) return 'Claude ${claudeBare.group(1)}';

  // gpt-<版本>[-<后缀>…] / chatgpt-<版本>[-<后缀>…]
  final gpt = RegExp(
    r'^(chat)?gpt-(\d+(?:\.\d+)?[a-z]?)((?:-[a-z0-9.]+)*)$',
  ).firstMatch(lower);
  if (gpt != null) {
    final suffix = suffixOf(gpt.group(3)!);
    final brand = gpt.group(1) != null ? 'ChatGPT' : 'GPT';
    return '$brand ${gpt.group(2)}${suffix.isEmpty ? '' : ' $suffix'}';
  }

  // 0.2.14：Grok 的生图 / 生视频模型。
  //   grok-imagine-image → Grok Imagine Image
  //   grok-imagine-image-2.0 → Grok Imagine Image 2.0
  //   grok-imagine-image-quality → Grok Imagine Image quality
  //   grok-imagine-video → Grok Imagine Video
  //   grok-imagine-video-1.5 → Grok Imagine Video 1.5
  final grokImagine = RegExp(
    r'^grok-imagine-(image|video)((?:-[a-z0-9.]+)*)$',
  ).firstMatch(lower);
  if (grokImagine != null) {
    final kind = grokImagine.group(1)!;
    final kindName = kind[0].toUpperCase() + kind.substring(1);
    final suffix = grokImagine
        .group(2)!
        .split('-')
        .where((s) => s.isNotEmpty)
        .join(' ');
    return 'Grok Imagine $kindName${suffix.isEmpty ? '' : ' $suffix'}';
  }
  final grokImagineBare = RegExp(r'^grok-imagine$').firstMatch(lower);
  if (grokImagineBare != null) return 'Grok Imagine';

  // grok-<版本或系列>[-<后缀>…]：grok-4.7 → Grok 4.7，grok-build-0.1 → Grok Build 0.1，
  // grok-composer-2.5-fast → Grok Composer 2.5 fast
  final grok = RegExp(
    r'^grok-([a-z0-9.]+)((?:-[a-z0-9.]+)*)$',
  ).firstMatch(lower);
  if (grok != null) {
    final head = grok.group(1)!;
    final headText = RegExp(r'^\d').hasMatch(head)
        ? head
        : head[0].toUpperCase() + head.substring(1);
    final suffix = grok
        .group(2)!
        .split('-')
        .where((s) => s.isNotEmpty)
        .join(' ');
    return 'Grok $headText${suffix.isEmpty ? '' : ' $suffix'}';
  }
  return raw;
}
