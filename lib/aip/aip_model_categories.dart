// 模型选择面板里的“分类”：先选 Claude / GPT / Grok，再选具体型号。
//
// **分类规则只在这里改**。判断顺序：
//   1. 模型名的前缀（claude-… 归 Claude；gpt-… / chatgpt-… / o1、o3、o4… / codex… 归 GPT；
//      grok-… 归 Grok）；
//   2. 前缀认不出来时看它挂在哪个服务商下面（Claude 服务商 → Claude，GPT 服务商 → GPT，
//      Grok 服务商 → Grok）；
//   3. 还认不出来的归“其他”。
// 以后网关多了别的家（比如 Gemini），在 [all] 里加一项即可，面板会自动多出一个分类；
// 一个模型都没有的分类不显示。
import 'aip_config.dart';

class AipModelCategory {
  const AipModelCategory({
    required this.id,
    required this.label,
    this.prefixes = const <String>[],
    this.providerKey,
    this.dropNamePrefix,
  });

  /// 内部标识（也用在界面测试的 key 里）。
  final String id;

  /// 面板上显示的名字。
  final String label;

  /// 模型名（小写）以这些开头就归这一类。前缀后面不能紧跟字母
  /// （`o1-mini` 算 o1，`opus…` 不算 o）。
  final List<String> prefixes;

  /// 前缀认不出来时：挂在这个服务商下面的模型归这一类。
  final String? providerKey;

  /// “常用”那一排的短名字里可以省掉的开头（图标已经说明是哪一家）：
  /// Claude Opus 5.5 → Opus 5.5。为空表示不省。
  final String? dropNamePrefix;

  bool matchesId(String modelId) {
    // 平台偶尔会带服务商前缀（如 anthropic/claude-opus-5-6）：按最后一段认。
    final id = modelId.trim().toLowerCase().split('/').last;
    for (final p in prefixes) {
      if (!id.startsWith(p)) continue;
      if (id.length == p.length) return true;
      final next = id.codeUnitAt(p.length);
      final isLetter = next >= 0x61 && next <= 0x7a;
      if (!isLetter) return true;
    }
    return false;
  }
}

abstract final class AipModelCategories {
  static const AipModelCategory claude = AipModelCategory(
    id: 'claude',
    label: 'Claude',
    prefixes: ['claude'],
    providerKey: AipConfig.claudeProviderKey,
    dropNamePrefix: 'Claude ',
  );

  static const AipModelCategory gpt = AipModelCategory(
    id: 'gpt',
    label: 'GPT',
    prefixes: ['gpt', 'chatgpt', 'o1', 'o3', 'o4', 'o5', 'codex'],
    providerKey: AipConfig.gptProviderKey,
  );

  /// 0.2.12 起第三个：Grok（grok-4.7、grok-build-0.1、grok-composer-2.5-fast …）。
  static const AipModelCategory grok = AipModelCategory(
    id: 'grok',
    label: 'Grok',
    prefixes: ['grok'],
    providerKey: AipConfig.grokProviderKey,
    dropNamePrefix: 'Grok ',
  );

  /// 认不出来的都放这里；只有真的出现了这样的模型才显示。
  static const AipModelCategory other = AipModelCategory(
    id: 'other',
    label: '其他',
  );

  /// 面板上的分类，按显示顺序。
  static const List<AipModelCategory> all = [claude, gpt, grok];

  /// 0.2.14：每个分类里“系列”分组的显示顺序（面板里的折叠组按这个排）。
  /// GPT 的版本组（GPT 6.1 …）、o 系列和生图组由 [familyRank] 单独排：
  /// GPT x → Codex → o 系列 → Image → 其他。
  static const Map<String, List<String>> _familyOrder = {
    'claude': ['Opus', 'Sonnet', 'Haiku', 'Fable', 'Mythos'],
    'grok': ['Grok 4', 'Grok Build', 'Grok Composer', 'Image', 'Video'],
  };

  static final _gptVersion = RegExp(
    r'^(?:chat)?gpt[-_ ]?(\d+(?:\.\d+)?[a-z]?)(?:[-_: ]|$)',
  );
  static final _oSeries = RegExp(r'^(o\d+)(?:[-_: ]|$)');
  static final _oFamily = RegExp(r'^o(\d+)$');
  static final _grokVersion = RegExp(
    r'^grok[-_ ]?(\d+(?:\.\d+)?[a-z]?)(?:[-_: ]|$)',
  );
  /// 0.2.14：Grok 的生图 / 生视频模型（grok-imagine-image* / grok-imagine-video*）。
  /// 不算聊天模型，但在面板里各自单独成组，不再落到“其他”。
  static final _grokImageModel = RegExp(
    r'^grok-imagine-image(?:[-_.]|$)',
  );
  static final _grokVideoModel = RegExp(
    r'^grok-imagine-video(?:[-_.]|$)',
  );
  /// 生图模型：gpt-image-*、chatgpt-image-*、dall-e-*（以及名字里带 image 的 GPT 模型）。
  static final _imageModel = RegExp(
    r'^(?:gpt-image|chatgpt-image|dall-e)(?:[-_.]|$)',
  );

  /// 只影响列表分组，不改变模型 ID、服务商或可用范围。
  static String family(AipModelCategory category, String modelId) {
    final id = modelId.trim().toLowerCase().split('/').last;
    final parts = id.split(RegExp(r'[-_: ]+'));
    if (category == claude) {
      // 0.2.14：Mythos（claude-mythos-*）像 Opus / Sonnet / Haiku / Fable 一样单独成组。
      for (final name in const ['Opus', 'Sonnet', 'Haiku', 'Fable', 'Mythos']) {
        if (parts.contains(name.toLowerCase())) return name;
      }
    } else if (category == gpt) {
      // 0.2.14：生图模型单独一组“Image”，不再落到“其他”。
      if (_imageModel.hasMatch(id) || parts.contains('image')) return 'Image';
      if (parts.contains('codex')) return 'Codex';
      final version = _gptVersion.firstMatch(id);
      if (version != null) return 'GPT ${version[1]}';
      final reasoning = _oSeries.firstMatch(id);
      if (reasoning != null) return reasoning[1]!;
    } else if (category == grok) {
      // 0.2.14：Grok 的生图 / 生视频模型（grok-imagine-image* / grok-imagine-video*）
      // 各自单独成组，不再落到“其他”。
      if (_grokImageModel.hasMatch(id)) return 'Image';
      if (_grokVideoModel.hasMatch(id)) return 'Video';
      if (parts.contains('composer')) return 'Grok Composer';
      if (parts.contains('build')) return 'Grok Build';
      final version = _grokVersion.firstMatch(id);
      // grok-4.7 / grok-4.6 … 归在“Grok 4”一组
      if (version != null) {
        return 'Grok ${version[1]!.split('.').first}';
      }
    }
    return other.label;
  }

  /// 0.2.14：分组在面板里的显示顺序（越小越靠前；同名分组再按出现顺序）。
  ///   Claude：Opus / Sonnet / Haiku / Fable / Mythos（认不出的排后面）
  ///   GPT：GPT x 各版本 → Codex → o 系列（o1 / o3 / o4 …）→ Image（生图）
  ///   Grok：Grok 4 → Grok Build → Grok Composer → Image（生图）→ Video（生视频）
  /// “其他”永远排最后。
  static int familyRank(AipModelCategory category, String family) {
    if (family == other.label) return 1 << 20;
    final order = _familyOrder[category.id];
    if (order != null) {
      final i = order.indexOf(family);
      return i >= 0 ? i : order.length;
    }
    if (category == gpt) {
      if (family.startsWith('GPT ')) return 0;
      if (family == 'Codex') return 100;
      final o = _oFamily.firstMatch(family);
      if (o != null) return 200 + int.parse(o[1]!);
      if (family == 'Image') return 300;
      return 400;
    }
    return 500;
  }

  /// 这个模型归哪一类。
  static AipModelCategory of(String providerKey, String modelId) {
    for (final c in all) {
      if (c.matchesId(modelId)) return c;
    }
    for (final c in all) {
      if (c.providerKey != null && c.providerKey == providerKey) return c;
    }
    return other;
  }

  /// 一批模型里实际出现了哪些分类，按 [all] 的顺序，“其他”排最后。
  static List<AipModelCategory> present(
    Iterable<({String providerKey, String modelId})> models,
  ) {
    final seen = <String>{};
    for (final m in models) {
      seen.add(of(m.providerKey, m.modelId).id);
    }
    return [
      for (final c in all)
        if (seen.contains(c.id)) c,
      if (seen.contains(other.id)) other,
    ];
  }

  /// “常用”那一排用的短名字：Claude Opus 5.5 → Opus 5.5，GPT 6.1 sol 不变。
  static String shortName(AipModelCategory category, String displayName) {
    final drop = category.dropNamePrefix;
    if (drop != null &&
        displayName.length > drop.length &&
        displayName.toLowerCase().startsWith(drop.toLowerCase())) {
      return displayName.substring(drop.length);
    }
    return displayName;
  }
}
