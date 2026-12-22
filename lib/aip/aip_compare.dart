// “同时问两个模型、对比回答”：规则都放在这里（0.2.0）。
//
// 数据怎么存：
//   - 两个回答是同一条消息（同一个 groupId）的两个版本，各自带 modelId / providerId；
//     不改表。当前显示的那个版本 = 下一句的上文（就是现有的“版本”机制）。
//   - 开关是“这个对话的状态”，存在对话的 extras 里（[extrasKey]）；新对话没有这一项 = 关。
//   - 排法（标签切换 / 上下卡片）和“费用提醒看过没有”是全局设置，在 SettingsProvider。
//
// 引擎那边（ChatActions）只认“第二个模型是谁”；这里不发请求。
import 'package:flutter/material.dart';

import '../core/models/chat_message.dart';
import '../core/models/conversation.dart';
import 'aip_config.dart';
import 'aip_model_categories.dart';

/// 一个模型：挂在哪个服务商下面 + 模型编号。
typedef AipModelRef = ({String providerKey, String modelId});

/// 两个回答怎么排（竖屏）。横屏够宽时自动左右两栏，不在这里选。
enum AipCompareLayout {
  /// 回答上方一排模型标签，一次看一个（默认）。
  tabs,

  /// 上下两张卡片，长回答先折叠。
  cards;

  static AipCompareLayout parse(String? raw) =>
      raw == 'cards' ? AipCompareLayout.cards : AipCompareLayout.tabs;
}

/// 包在“上下卡片 / 左右两栏”里选中的那个回答外面：卡片头上已经有模型名了，
/// 回答自己的那一行模型名就不再显示（时间照常显示）。
class AipCompareCardScope extends InheritedWidget {
  const AipCompareCardScope({super.key, required super.child});

  static bool hidesModelName(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AipCompareCardScope>() != null;

  @override
  bool updateShouldNotify(AipCompareCardScope oldWidget) => false;
}

/// 对比回答里的一个标签（一个模型一个）。
class AipCompareTab {
  const AipCompareTab({
    required this.providerKey,
    required this.modelId,
    required this.message,
    required this.ordinal,
    required this.count,
    required this.selected,
  });

  final String providerKey;
  final String modelId;

  /// 这个标签代表的那个版本：选中的版本属于这个模型时就是它，否则是这个模型最新的那个。
  final ChatMessage message;

  /// 这个模型答过几次、[message] 是第几次（从 1 数）。重新生成会多出一次。
  final int ordinal;
  final int count;

  /// 当前显示的就是这个标签。
  final bool selected;

  int get version => message.version;
  String get key => '$providerKey::$modelId';
}

abstract final class AipCompare {
  /// 最多同时问几个模型。界面和引擎都只按 2 个做。
  static const int maxModels = 2;

  /// 对话 extras 里的键：`{'provider': 'GPT', 'model': 'gpt-6.1-sol'}`。没有这一项 = 关。
  static const String extrasKey = 'aipCompare';

  /// 对话 extras 里的键：这个对话里用过对比（常驻、单句、事后都算）。
  /// 只用来在对话列表里打个小标记，关掉对比也不清。
  static const String usedKey = 'aipCompareUsed';

  /// 屏幕这么宽（横屏、平板）时自动左右两栏。
  static const double sideBySideMinWidth = 600;

  /// 上下卡片里，回答超过这么高就先折叠。
  static const double cardCollapsedHeight = 190;

  // ---------------------------------------------------------------- 开关

  /// 这个对话开着对比时的第二个模型；没开返回 null。
  static AipModelRef? partnerOf(Conversation? conversation) =>
      partnerIn(conversation?.extras);

  static AipModelRef? partnerIn(Map<String, dynamic>? extras) {
    final raw = extras?[extrasKey];
    if (raw is! Map) return null;
    final provider = raw['provider'];
    final model = raw['model'];
    if (provider is! String || model is! String) return null;
    if (provider.trim().isEmpty || model.trim().isEmpty) return null;
    return (providerKey: provider, modelId: model);
  }

  /// 打开（或换第二个模型）。返回新的 extras。
  static Map<String, dynamic> withPartner(
    Map<String, dynamic> extras,
    AipModelRef partner,
  ) => <String, dynamic>{
    ...extras,
    extrasKey: <String, dynamic>{
      'provider': partner.providerKey,
      'model': partner.modelId,
    },
  };

  /// 关掉。返回新的 extras。
  static Map<String, dynamic> without(Map<String, dynamic> extras) =>
      <String, dynamic>{...extras}..remove(extrasKey);

  /// 这个对话里有没有对比回答（对话列表里据此打标记）。
  static bool wasUsed(Conversation? conversation) =>
      conversation != null &&
      (conversation.extras[usedKey] == true || partnerOf(conversation) != null);

  /// 记下“用过对比”。已经记过就原样返回。
  static Map<String, dynamic> markUsed(Map<String, dynamic> extras) =>
      extras[usedKey] == true
      ? extras
      : <String, dynamic>{...extras, usedKey: true};

  static bool same(AipModelRef? a, AipModelRef? b) =>
      a != null &&
      b != null &&
      a.providerKey == b.providerKey &&
      a.modelId == b.modelId;

  /// 真正发出去时用的第二个模型：和主模型一样、已经不在可用清单里的都不算。
  static AipModelRef? effectivePartner({
    required AipModelRef? partner,
    required AipModelRef primary,
    bool Function(AipModelRef model)? isAvailable,
  }) {
    if (partner == null || same(partner, primary)) return null;
    if (isAvailable != null && !isAvailable(partner)) return null;
    return partner;
  }

  /// 打开开关、或者点“对比”时默认配哪一个：
  ///   当前是 Claude → 默认的 GPT 模型；当前是 GPT → 默认的 Claude 模型；
  ///   当前是 Grok → 默认的 Claude 模型；
  ///   另一家没有可用的模型（没登录那一家）→ 同一家的下一个；只有一个模型 → null。
  /// [available] 按面板上的顺序给；[preferred] 是“常用”里的（先从这里面挑）。
  static AipModelRef? suggestPartner({
    required AipModelRef current,
    required List<AipModelRef> available,
    List<AipModelRef> preferred = const <AipModelRef>[],
  }) {
    final mine = AipModelCategories.of(current.providerKey, current.modelId);
    bool otherFamily(AipModelRef m) =>
        AipModelCategories.of(m.providerKey, m.modelId).id != mine.id;
    bool usable(AipModelRef m) =>
        !same(m, current) && available.any((a) => same(a, m));

    // 另一家的主力
    final flagship = mine.id == AipModelCategories.claude.id
        ? (
            providerKey: AipConfig.gptProviderKey,
            modelId: AipConfig.defaultGptModel,
          )
        : (
            providerKey: AipConfig.claudeProviderKey,
            modelId: AipConfig.defaultClaudeModel,
          );
    if (usable(flagship) && otherFamily(flagship)) return flagship;
    for (final m in [...preferred, ...available]) {
      if (usable(m) && otherFamily(m)) return m;
    }
    for (final m in [...preferred, ...available]) {
      if (usable(m)) return m;
    }
    return null;
  }

  // ---------------------------------------------------------------- 标签

  /// 这一条回答的各个版本里出现了几个不同的模型。
  static int distinctModels(Iterable<ChatMessage> versions) {
    final seen = <String>{};
    for (final v in versions) {
      final p = v.providerId, m = v.modelId;
      if (v.role != 'assistant' || p == null || m == null) continue;
      seen.add('$p::$m');
    }
    return seen.length;
  }

  /// 是不是“对比回答”：同一条回答的版本里有两个以上不同的模型。
  static bool isCompareGroup(Iterable<ChatMessage> versions) =>
      distinctModels(versions) >= 2;

  /// 一个模型一个标签，按模型第一次出现的先后排。
  static List<AipCompareTab> tabsFor(
    List<ChatMessage> versions, {
    required int selectedVersion,
  }) {
    final sorted = [
      for (final v in versions)
        if (v.role == 'assistant' && v.providerId != null && v.modelId != null)
          v,
    ]..sort((a, b) => a.version.compareTo(b.version));
    final order = <String>[];
    final byModel = <String, List<ChatMessage>>{};
    for (final v in sorted) {
      final key = '${v.providerId}::${v.modelId}';
      byModel
          .putIfAbsent(key, () {
            order.add(key);
            return <ChatMessage>[];
          })
          .add(v);
    }
    if (order.length < 2) return const <AipCompareTab>[];
    return [
      for (final key in order)
        () {
          final list = byModel[key]!;
          var index = list.indexWhere((v) => v.version == selectedVersion);
          final selected = index >= 0;
          if (!selected) index = list.length - 1;
          final message = list[index];
          return AipCompareTab(
            providerKey: message.providerId!,
            modelId: message.modelId!,
            message: message,
            ordinal: index + 1,
            count: list.length,
            selected: selected,
          );
        }(),
    ];
  }

  /// 标签上写的名字：Claude Opus 5.5 → Opus 5.5（图标和颜色已经说明是哪一家）。
  static String shortName(AipModelRef model, String displayName) =>
      AipModelCategories.shortName(
        AipModelCategories.of(model.providerKey, model.modelId),
        displayName,
      );

  /// “这个模型答过不止一次”时名字后面的小角标：② ③ …
  static String ordinalMark(int ordinal, int count) {
    if (count <= 1) return '';
    const marks = ['①', '②', '③', '④', '⑤', '⑥', '⑦', '⑧', '⑨'];
    return ordinal >= 1 && ordinal <= marks.length
        ? ' ${marks[ordinal - 1]}'
        : ' ($ordinal)';
  }

  // ---------------------------------------------------------------- 颜色

  /// 区分各家用的强调色：Claude 偏暖（陶土橙）、GPT 偏冷（青绿）、Grok 偏靛紫、其他用主题色。
  /// 只用在标签的描边、名字和状态点上；大面积底色仍然是 App 自己的主题。
  static Color accent(
    AipModelRef model, {
    required Brightness brightness,
    required Color fallback,
  }) {
    final category = AipModelCategories.of(model.providerKey, model.modelId);
    final dark = brightness == Brightness.dark;
    if (category.id == AipModelCategories.claude.id) {
      return dark ? const Color(0xFFE58A5F) : const Color(0xFFB9562B);
    }
    if (category.id == AipModelCategories.gpt.id) {
      return dark ? const Color(0xFF38C3A2) : const Color(0xFF0F7F69);
    }
    if (category.id == AipModelCategories.grok.id) {
      return dark ? const Color(0xFFA99BFF) : const Color(0xFF5B4BC4);
    }
    return fallback;
  }

  // ---------------------------------------------------------------- 文案

  static const String switchTitle = '同时问两个模型';
  static const String switchHint = '只对当前对话生效 · 每句会问两个模型，费用大约翻倍';

  static const String costNoticeTitle = '同时问两个模型';
  static const String costNoticeBody =
      '打开后，这个对话里你发的每一句都会同时发给两个模型，各自回答，方便对比。\n\n'
      '· 每句会问两个模型，费用大约翻倍。\n'
      '· 只对当前对话生效，新对话默认是关的；点输入框上方“对比中”右边的叉可以随时关掉。\n'
      '· 当前显示的那个回答会作为接着聊的上文，另一个留着，随时能切回去看。\n'
      '· 只想对比某一句：在回答下面点“对比”，或者长按发送键。';
  static const String costNoticeOk = '知道了';

  static const String continueHint = '当前显示的回答会作为接着聊的上文';

  static String stripText(String first, String second) =>
      '对比中：$first + $second';

  static String askAlsoLabel(String name) => '这一句同时问 $name';
  static const String askAlsoHint = '只对这一句生效，会多用一次这个模型的额度';

  static const String compareButton = '对比';
  static const String compareSheetTitle = '让哪个模型也答这一句？';
  static const String compareSheetHint = '会多用一次所选模型的额度；答完后两个回答可以来回切换';

  static const String statusWriting = '写作中…';
  static const String statusFailed = '没成功';
  static const String useThis = '用这个继续';
  static const String usingThis = '接着聊这个';
  static const String expand = '展开全文';
  static const String collapse = '收起';

  static const String layoutTitle = '对比回答怎么排';
  static const String layoutTabs = '标签切换';
  static const String layoutTabsHint = '一次看一个，点标签或左右滑动切换';
  static const String layoutCards = '上下卡片';
  static const String layoutCardsHint = '两个回答都摊开，长的先折叠';
  static const String layoutLandscapeHint = '手机横过来（或在平板上）会自动变成左右两栏';
  // 卡片旁边的小切换按钮（文案短）
  static const String layoutToggleToCards = '卡片';
  static const String layoutToggleToCardsSemantic = '切换成上下卡片';
  static const String layoutToggleToTabs = '标签';
  static const String layoutToggleToTabsSemantic = '切换成标签切换';

  /// 对话列表里“这条是对比”的小标记（读屏用的说明）。
  static const String historyBadge = '对比';
}
