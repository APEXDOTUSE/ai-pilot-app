// AI Pilot 的模型选择面板（手机）。
//
// 从上到下：
//   搜索框
//   “常用”一排：主力模型 + 用户设为常用的 + 最近用过的（规则在 aip_pinned_models.dart），点一下就选中
//   分类：Claude / GPT / …（规则在 aip_model_categories.dart），点一下或左右滑切换
//   当前分类下的具体型号，长列表按系列折叠
// 搜索时不分页，直接按分类列出匹配的型号。
// 长按任一型号（或点右边的心形）= 设为常用 / 取消常用。
//
// 对话里打开时，搜索框下面多一张“同时问两个模型”的开关卡（0.2.0，规则在 aip_compare.dart）：
//   关着：和原来一样，点一个型号就选中并收起；
//   开着：点型号 = 勾选 / 取消，最多两个（①是主模型，②是对比的那个），改动立刻生效，
//         底部“完成”收起面板。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/providers/assistant_provider.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/services/haptics.dart';
import '../../core/services/model_spec/model_spec_resolver.dart';
import '../../features/home/widgets/model_icon.dart';
import '../../features/model/widgets/model_select_sheet.dart'
    show ModelSelection;
import '../../icons/lucide_adapter.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/widgets/ios_switch.dart';
import '../../shared/widgets/ios_tactile.dart';
import '../../shared/widgets/snackbar.dart';
import '../../theme/app_font_weights.dart';
import '../../theme/app_semantic_colors.dart';
import '../aip_compare.dart';
import '../aip_config.dart';
import '../aip_model_categories.dart';
import 'aip_compare_entry.dart';

class _Entry {
  _Entry({
    required this.providerKey,
    required this.id,
    required this.name,
    required this.category,
  });
  final String providerKey;
  final String id;
  final String name;
  final AipModelCategory category;
  String get key => '$providerKey::$id';
}

/// 对话里打开面板时带上的“同时问两个模型”开关。
class AipPickerCompare {
  const AipPickerCompare({required this.partner, required this.onApply});

  /// 打开面板时这个对话的第二个模型；没开对比是 null。
  final AipModelRef? partner;

  /// 开关或勾选的模型变了就调（立刻生效，不等面板关闭）。
  /// [partner] 为 null = 只问 [primary] 一个。
  final Future<void> Function(AipModelRef primary, AipModelRef? partner)
  onApply;
}

class AipModelPickerSheet extends StatefulWidget {
  const AipModelPickerSheet({
    super.key,
    this.limitProviderKey,
    this.initialProviderKey,
    this.initialModelId,
    this.allowInherit = false,
    this.inheritLabel,
    this.compare,
    this.footer,
  });

  /// 非空时顶部显示“同时问两个模型”的开关（只在对话里选模型时给）。
  final AipPickerCompare? compare;

  /// AI Pilot（0.2.10）：固定在面板底部的一栏（标题栏点开时放“思考强度”）。选完模型照常收起面板。
  final Widget? footer;

  /// 只列这个服务商的模型（设置里按服务商选默认模型时用）。此时不显示“常用”。
  final String? limitProviderKey;
  final String? initialProviderKey;
  final String? initialModelId;

  /// 顶上多一个“跟随助手”按钮（会话单独指定过模型时用来取消指定）。
  final bool allowInherit;
  final String? inheritLabel;

  @override
  State<AipModelPickerSheet> createState() => _AipModelPickerSheetState();
}

class _AipModelPickerSheetState extends State<AipModelPickerSheet> {
  final TextEditingController _search = TextEditingController();
  final DraggableScrollableController _sheet = DraggableScrollableController();
  static const double _sheetSize = 0.82;

  /// 用户选中的分类；为空表示还没选过，用当前模型所在的分类。
  String? _categoryId;

  final _expanded = <(String, String), bool>{};

  /// 切分类时列表从哪边滑进来（1 = 从右，-1 = 从左）。
  int _slide = 1;

  // “同时问两个模型”：开没开、勾了哪两个（第一个是主模型）。
  late bool _compareOn = widget.compare?.partner != null;
  late List<AipModelRef> _picked;

  /// 0.2.15：打开面板时的主模型。对比开着、把模型全部去掉时回退到它。
  AipModelRef? _openedRef;

  @override
  void initState() {
    super.initState();
    final partner = widget.compare?.partner;
    final current = widget.compare == null
        ? null
        : _refOf(_currentKey(context.read<SettingsProvider>()));
    _openedRef = current;
    _picked = [
      ?current,
      if (partner != null && !AipCompare.same(partner, current)) partner,
    ];
  }

  /// 在面板里改过主模型之后，“当前模型”以它为准。
  String? _primaryOverride;

  static String _keyOf(AipModelRef m) => '${m.providerKey}::${m.modelId}';

  static AipModelRef? _refOf(String key) {
    final cut = key.indexOf('::');
    if (cut <= 0 || cut + 2 >= key.length) return null;
    return (
      providerKey: key.substring(0, cut),
      modelId: key.substring(cut + 2),
    );
  }

  bool _isPicked(_Entry e) => _picked.any((m) => _keyOf(m) == e.key);

  /// 这一行算不算“选中”：对比开着看勾选，关着看当前模型。
  bool _isSelected(_Entry e, String currentKey) =>
      _compareOn ? _isPicked(e) : e.key == currentKey;

  /// 对比开着、已经勾满两个时，别的型号不再变灰：
  /// 点一个新的是把“对比的那个”（第二个）换掉，主模型不动。
  bool _isDimmed(_Entry e) => false;

  Future<void> _applyCompare() async {
    final compare = widget.compare;
    if (compare == null) return;
    // 0.2.15：模型被全部去掉时 `_picked` 是空的：回到打开面板时的主模型（只问一个），
    // 不再直接 return——不然对话会一直停在已经被去掉的那个模型上。
    final primary = _picked.isNotEmpty ? _picked.first : _openedRef;
    if (primary == null) return;
    _primaryOverride = _keyOf(primary);
    final second = _compareOn && _picked.length > 1 ? _picked[1] : null;
    try {
      await compare.onApply(primary, second);
    } catch (_) {
      // 0.2.15：应用失败（网络、数据库等）不打断面板操作，也不留未处理的异常
    }
  }

  Future<void> _toggleCompare(bool on) async {
    final settings = context.read<SettingsProvider>();
    final current = _picked.isNotEmpty
        ? _picked.first
        : _refOf(_currentKey(settings));
    if (current == null) return;
    if (on) {
      final partner = aipCompareSuggest(settings, current);
      setState(() {
        _compareOn = true;
        _picked = [current, ?partner];
      });
      await _applyCompare();
      // 第一次打开：说清楚费用大约翻倍（只弹这一次）
      if (mounted) await showAipCompareCostNoticeOnce(context);
    } else {
      setState(() {
        _compareOn = false;
        _picked = [current];
      });
      await _applyCompare();
    }
  }

  void _pickCompare(_Entry e) {
    final ref = (providerKey: e.providerKey, modelId: e.id);
    final index = _picked.indexWhere((m) => AipCompare.same(m, ref));
    if (index >= 0) {
      Haptics.soft();
      setState(() => _picked = [..._picked]..removeAt(index));
    } else if (_picked.length < AipCompare.maxModels) {
      Haptics.soft();
      setState(() => _picked = [..._picked, ref]);
    } else {
      // 已经满两个：新点的直接顶替“对比的那个”（第二个），主模型（第一个）不变。
      // 之前这里只弹提示、不改选择，用户点自己想对比的型号没反应，选择一直停在自动配的那一对上。
      Haptics.soft();
      setState(() => _picked = [..._picked]..[AipCompare.maxModels - 1] = ref);
    }
    unawaited(_applyCompare());
  }

  @override
  void dispose() {
    _search.dispose();
    _sheet.dispose();
    super.dispose();
  }

  List<_Entry> _entries(SettingsProvider settings) {
    final keys = <String>[
      ...AipConfig.providerKeys,
      for (final k in settings.providerConfigs.keys)
        if (!AipConfig.providerKeys.contains(k) && k.trim().isNotEmpty) k,
    ];
    final out = <_Entry>[];
    for (final key in keys) {
      final limit = widget.limitProviderKey;
      if (limit != null && limit.trim().isNotEmpty && key != limit) continue;
      final cfg = settings.getProviderConfig(key, defaultName: key);
      if (!cfg.enabled) continue;
      for (final id in cfg.enabledModels) {
        out.add(
          _Entry(
            providerKey: key,
            id: id,
            name: ModelSpecResolver.instance.spec(cfg, id).displayName,
            category: AipModelCategories.of(key, id),
          ),
        );
      }
    }
    return out;
  }

  String _currentKey(SettingsProvider settings) {
    final override = _primaryOverride;
    if (override != null) return override;
    final hasInitial =
        widget.initialProviderKey != null && widget.initialModelId != null;
    String? provider = widget.initialProviderKey;
    String? model = widget.initialModelId;
    if (!hasInitial) {
      AssistantProvider? assistants;
      try {
        assistants = context.read<AssistantProvider>();
      } catch (_) {}
      provider =
          assistants?.currentAssistant?.chatModelProvider ??
          settings.currentModelProvider;
      model =
          assistants?.currentAssistant?.chatModelId ?? settings.currentModelId;
    }
    return provider != null && model != null ? '$provider::$model' : '';
  }

  void _pick(_Entry e) {
    if (_compareOn && widget.compare != null) {
      _pickCompare(e);
      return;
    }
    Haptics.soft();
    Navigator.of(context).pop(ModelSelection(e.providerKey, e.id));
  }

  Future<void> _togglePin(_Entry e) async {
    final settings = context.read<SettingsProvider>();
    final wasPinned = settings.isModelPinned(e.providerKey, e.id);
    Haptics.light();
    await settings.togglePinModel(e.providerKey, e.id);
    if (!mounted) return;
    showAppSnackBar(
      context,
      message: wasPinned ? '已取消常用：${e.name}' : '已设为常用：${e.name}',
      type: NotificationType.success,
    );
  }

  void _selectCategory(
    List<AipModelCategory> categories,
    String id,
    String? fromId,
  ) {
    final from = categories.indexWhere((c) => c.id == fromId);
    final to = categories.indexWhere((c) => c.id == id);
    if (to < 0 || from == to) return;
    Haptics.soft();
    setState(() {
      _slide = to >= from ? 1 : -1;
      _categoryId = id;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final settings = context.watch<SettingsProvider>();
    final entries = _entries(settings);
    final currentKey = _currentKey(settings);
    final byKey = {for (final e in entries) e.key: e};
    final categories = AipModelCategories.present([
      for (final e in entries) (providerKey: e.providerKey, modelId: e.id),
    ]);
    // 默认停在当前模型所在的分类（0.2.15：只在 setState 里记用户选过的分类，build 里不再改状态）
    final categoryId =
        _categoryId != null && categories.any((c) => c.id == _categoryId)
        ? _categoryId!
        : byKey[currentKey]?.category.id ??
              (categories.isEmpty ? null : categories.first.id);
    final query = _search.text.trim().toLowerCase();
    final quick = widget.limitProviderKey == null
        ? [
            for (final k in settings.pinnedModels)
              if (byKey[k] != null) byKey[k]!,
          ]
        : const <_Entry>[];

    final slivers = <Widget>[];
    if (entries.isEmpty) {
      slivers.add(_hint('还没有可用的模型，稍后再试'));
    } else if (query.isNotEmpty) {
      var any = false;
      for (final c in categories) {
        final hits = [
          for (final e in entries)
            if (e.category.id == c.id &&
                (e.id.toLowerCase().contains(query) ||
                    e.name.toLowerCase().contains(query) ||
                    c.label.toLowerCase().contains(query) ||
                    AipModelCategories.family(
                      c,
                      e.id,
                    ).toLowerCase().contains(query)))
              e,
        ];
        if (hits.isEmpty) continue;
        any = true;
        if (categories.length > 1) slivers.add(_label(c.label));
        slivers.add(_list(hits, currentKey, entries));
      }
      if (!any) slivers.add(_hint('没有找到“${_search.text.trim()}”'));
    } else {
      if (widget.allowInherit) {
        slivers.add(
          SliverToBoxAdapter(
            child: _inheritButton(
              widget.inheritLabel ?? l10n.modelSelectSheetFollowAssistant,
            ),
          ),
        );
      }
      if (quick.isNotEmpty) {
        slivers.add(_label(l10n.modelSelectSheetFavoritesSection));
        slivers.add(
          SliverToBoxAdapter(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Row(
                key: const ValueKey('aip-quick-row'),
                spacing: 8,
                children: [for (final e in quick) _quickChip(e, currentKey)],
              ),
            ),
          ),
        );
      }
      if (categories.length > 1) {
        slivers.add(
          SliverPersistentHeader(
            pinned: true,
            delegate: _PinnedHeader(
              height: 60,
              color: context.overlaySurface,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _CategoryTabs(
                  categories: categories,
                  selectedId: categoryId!,
                  counts: {
                    for (final c in categories)
                      c.id: entries.where((e) => e.category.id == c.id).length,
                  },
                  onSelect: (id) =>
                      _selectCategory(categories, id, categoryId),
                ),
              ),
            ),
          ),
        );
      }
      final shown = [
        for (final e in entries)
          if (e.category.id == categoryId) e,
      ];
      slivers.add(
        // 切分类时列表轻轻滑入，方向跟着分类的左右
        SliverToBoxAdapter(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 180),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeIn,
            layoutBuilder: (current, previous) =>
                Stack(alignment: Alignment.topCenter, children: [?current]),
            transitionBuilder: (child, animation) => FadeTransition(
              opacity: animation,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: Offset(0.06 * _slide, 0),
                  end: Offset.zero,
                ).animate(animation),
                child: child,
              ),
            ),
            child: Column(
              key: ValueKey('aip-category-list-$categoryId'),
              mainAxisSize: MainAxisSize.min,
              children: _familyRows(shown, currentKey, entries),
            ),
          ),
        ),
      );
    }
    slivers.add(const SliverToBoxAdapter(child: SizedBox(height: 16)));

    return SafeArea(
      top: false,
      child: AnimatedPadding(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom,
        ),
        child: DraggableScrollableSheet(
          controller: _sheet,
          expand: false,
          initialChildSize: _sheetSize,
          maxChildSize: _sheetSize,
          minChildSize: 0.4,
          builder: (c, controller) => Column(
            children: [
              const SizedBox(height: 8),
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.onSurface.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                child: _searchField(l10n),
              ),
              if (widget.compare != null) _compareCard(settings),
              Expanded(
                child: GestureDetector(
                  // 左右滑切换分类
                  behavior: HitTestBehavior.translucent,
                  onHorizontalDragEnd: query.isNotEmpty || categories.length < 2
                      ? null
                      : (d) {
                          final v = d.primaryVelocity ?? 0;
                          if (v.abs() < 250) return;
                          final i = categories.indexWhere(
                            (c) => c.id == categoryId,
                          );
                          final j = v < 0 ? i + 1 : i - 1;
                          if (j < 0 || j >= categories.length) return;
                          _selectCategory(
                            categories,
                            categories[j].id,
                            categoryId,
                          );
                        },
                  child: CustomScrollView(
                    key: const ValueKey('aip-model-picker-scroll'),
                    controller: controller,
                    slivers: slivers,
                  ),
                ),
              ),
              if (widget.footer != null) widget.footer!,
              if (widget.compare != null && _compareOn) _doneBar(),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _familyRows(
    List<_Entry> shown,
    String currentKey,
    List<_Entry> entries,
  ) {
    List<Widget> rows(List<_Entry> models) => [
      for (final e in models) _row(e, currentKey, entries),
    ];
    if (shown.length <= 5) return rows(shown);

    final groups = <String, List<_Entry>>{};
    for (final e in shown) {
      final name = AipModelCategories.family(e.category, e.id);
      (groups[name] ??= []).add(e);
    }
    if (groups.length == 1) return rows(shown);

    final category = shown.first.category;
    // 0.2.14：分组按固定顺序排（Claude: Opus / Sonnet / Haiku / Fable / Mythos；
    // GPT: GPT x → Codex → o 系列 → Image → 其他；Grok: 4 / Build / Composer），
    // 同一档的再按模型出现的先后（稳定排序）。
    final ordered = groups.entries.toList();
    final seenAt = <String, int>{
      for (var i = 0; i < ordered.length; i++) ordered[i].key: i,
    };
    ordered.sort((a, b) {
      final ra = AipModelCategories.familyRank(category, a.key);
      final rb = AipModelCategories.familyRank(category, b.key);
      if (ra != rb) return ra.compareTo(rb);
      return seenAt[a.key]!.compareTo(seenAt[b.key]!);
    });
    final hasSelection = shown.any((e) => _isSelected(e, currentKey));
    final result = <Widget>[];
    for (final group in ordered) {
      final key = (category.id, group.key);
      final selected = group.value.any((e) => _isSelected(e, currentKey));
      // 0.2.15：build 里不再改状态；没点过折叠头时按“选中 / 第一个系列”默认展开
      final open =
          _expanded[key] ??
          (selected || (!hasSelection && group.key == ordered.first.key));
      result.add(_familyHeader(key, group.value.length, selected, open));
      if (open) result.addAll(rows(group.value));
    }
    return result;
  }

  Widget _familyHeader(
    (String, String) key,
    int count,
    bool selected,
    bool open,
  ) {
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurface.withValues(alpha: 0.6);
    return Semantics(
      button: true,
      expanded: open,
      child: IosCardPress(
        key: ValueKey('aip-family-${key.$1}-${key.$2}'),
        baseColor: Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        onTap: () => setState(() => _expanded[key] = !open),
        padding: const EdgeInsets.symmetric(horizontal: 18),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Row(
            children: [
              AnimatedRotation(
                turns: open ? 0.25 : 0,
                duration: const Duration(milliseconds: 160),
                child: Icon(Lucide.ChevronRight, size: 17, color: muted),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  key.$2,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: AppFontWeights.semibold,
                    color: selected ? cs.primary : cs.onSurface,
                  ),
                ),
              ),
              if (selected && !open) ...[
                Icon(Lucide.Check, size: 16, color: cs.primary),
                const SizedBox(width: 8),
              ],
              Text('$count', style: TextStyle(fontSize: 13, color: muted)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _searchField(AppLocalizations l10n) {
    final cs = Theme.of(context).colorScheme;
    OutlineInputBorder border(Color color) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: color),
    );
    return TextField(
      key: const ValueKey('aip-model-search'),
      controller: _search,
      onChanged: (_) => setState(() {}),
      textInputAction: TextInputAction.search,
      style: TextStyle(color: cs.onSurface),
      cursorColor: cs.primary,
      decoration: InputDecoration(
        hintText: '搜索模型',
        prefixIcon: Icon(
          Lucide.Search,
          size: 18,
          color: cs.onSurface.withValues(alpha: 0.6),
        ),
        suffixIcon: _search.text.isEmpty
            ? null
            : IconButton(
                icon: Icon(
                  Lucide.X,
                  size: 18,
                  color: cs.onSurface.withValues(alpha: 0.6),
                ),
                splashColor: Colors.transparent,
                highlightColor: Colors.transparent,
                // 读屏读作“清除搜索”
                tooltip: '清除搜索',
                onPressed: () => setState(_search.clear),
              ),
        suffixIconConstraints: const BoxConstraints(
          minWidth: 40,
          minHeight: 40,
        ),
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 12,
        ),
        filled: true,
        fillColor: context.appColors.surfaceFill,
        border: border(cs.outlineVariant.withValues(alpha: 0.4)),
        enabledBorder: border(cs.outlineVariant.withValues(alpha: 0.4)),
        focusedBorder: border(cs.primary.withValues(alpha: 0.5)),
      ),
    );
  }

  Widget _label(String text) {
    final cs = Theme.of(context).colorScheme;
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 12, 16, 8),
        child: Text(
          text,
          style: TextStyle(
            fontSize: 12,
            fontWeight: AppFontWeights.semibold,
            color: cs.onSurface.withValues(alpha: 0.6),
          ),
        ),
      ),
    );
  }

  Widget _hint(String text) {
    final cs = Theme.of(context).colorScheme;
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 48, 16, 24),
        child: Center(
          child: Text(
            text,
            style: TextStyle(
              fontSize: 14,
              color: cs.onSurface.withValues(alpha: 0.5),
            ),
          ),
        ),
      ),
    );
  }

  Widget _list(List<_Entry> items, String currentKey, List<_Entry> all) =>
      SliverList.builder(
        itemCount: items.length,
        itemBuilder: (context, i) => _row(items[i], currentKey, all),
      );

  Widget _inheritButton(String label) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: cs.primary.withValues(alpha: 0.32)),
        ),
        child: IosCardPress(
          key: const ValueKey('aip-model-inherit'),
          baseColor: cs.primary.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(14),
          pressedBlendStrength: 0.10,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          onTap: () =>
              Navigator.of(context).pop(const ModelSelection.inherit()),
          child: SizedBox(
            width: double.infinity,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Lucide.RotateCcw, size: 18, color: cs.primary),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      color: cs.primary,
                      fontWeight: AppFontWeights.semibold,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// “常用”里的一个：图标 + 短名字，点一下就选中。
  Widget _quickChip(_Entry e, String currentKey) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTap: () => _pick(e),
    onLongPress: () => _togglePin(e),
    // 胶囊本身三十几高，上下各让出一点，凑够 48 的点击区域
    child: SizedBox(
      height: 48,
      child: Center(widthFactor: 1, child: _quickChipVisual(e, currentKey)),
    ),
  );

  Widget _quickChipVisual(_Entry e, String currentKey) {
    final cs = Theme.of(context).colorScheme;
    final selected = _isSelected(e, currentKey);
    return Semantics(
      button: true,
      selected: selected,
      label: e.name,
      child: Opacity(
        opacity: _isDimmed(e) ? 0.42 : 1,
        child: IosCardPress(
          key: ValueKey('aip-quick-${e.key}'),
          baseColor: selected
              ? cs.primary.withValues(alpha: 0.12)
              : context.appColors.surfaceFill,
          border: Border.all(
            color: selected
                ? cs.primary.withValues(alpha: 0.55)
                : cs.outlineVariant.withValues(alpha: 0.3),
          ),
          borderRadius: BorderRadius.circular(999),
          pressedBlendStrength: 0.14,
          pressedScale: 0.96,
          haptics: false,
          padding: const EdgeInsets.fromLTRB(7, 6, 12, 6),
          onTap: () => _pick(e),
          onLongPress: () => _togglePin(e),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              CurrentModelIcon(
                providerKey: e.providerKey,
                modelId: e.id,
                size: 22,
                iconScale: .62,
              ),
              const SizedBox(width: 6),
              ExcludeSemantics(
                child: Text(
                  AipModelCategories.shortName(e.category, e.name),
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.2,
                    fontWeight: selected
                        ? AppFontWeights.semibold
                        : AppFontWeights.emphasis,
                    color: selected ? cs.primary : cs.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 分类下的一行：图标、名字、当前在用的打勾、右边心形设常用。
  Widget _row(_Entry e, String currentKey, List<_Entry> all) => Semantics(
    button: true,
    selected: _isSelected(e, currentKey),
    child: Opacity(
      opacity: _isDimmed(e) ? 0.42 : 1,
      child: _rowVisual(e, currentKey, all),
    ),
  );

  // ------------------------------------------------------------ 同时问两个模型

  Widget _compareCard(SettingsProvider settings) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: AnimatedContainer(
        key: const ValueKey('aip-compare-card'),
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          color: _compareOn
              ? cs.primary.withValues(alpha: 0.07)
              : context.appColors.surfaceFill,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: _compareOn
                ? cs.primary.withValues(alpha: 0.4)
                : cs.outlineVariant.withValues(alpha: 0.3),
          ),
        ),
        padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Lucide.Columns2,
                  size: 18,
                  color: _compareOn
                      ? cs.primary
                      : cs.onSurface.withValues(alpha: 0.7),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        AipCompare.switchTitle,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: AppFontWeights.semibold,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        AipCompare.switchHint,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.3,
                          color: cs.onSurface.withValues(alpha: 0.58),
                        ),
                      ),
                    ],
                  ),
                ),
                IosSwitch(
                  key: const ValueKey('aip-compare-switch'),
                  value: _compareOn,
                  semanticLabel: AipCompare.switchTitle,
                  onChanged: (value) => unawaited(_toggleCompare(value)),
                ),
              ],
            ),
            AnimatedSize(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topLeft,
              child: !_compareOn
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(0, 6, 6, 4),
                      child: Wrap(
                        key: const ValueKey('aip-compare-picked'),
                        spacing: 8,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (final (index, model) in _picked.indexed)
                            _pickedChip(settings, index, model),
                          if (_picked.length < AipCompare.maxModels)
                            Text(
                              _picked.isEmpty ? '请选择模型' : '再选一个模型（现在只会问一个）',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurface.withValues(alpha: 0.6),
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  /// 已勾选的一个：序号（①主模型 ②对比的）+ 图标 + 短名字；点一下去掉。
  Widget _pickedChip(SettingsProvider settings, int index, AipModelRef model) {
    final cs = Theme.of(context).colorScheme;
    final accent = AipCompare.accent(
      model,
      brightness: Theme.of(context).brightness,
      fallback: cs.primary,
    );
    final name = aipCompareShortName(settings, model);
    return Semantics(
      button: true,
      label: '${index == 0 ? '主模型' : '对比的模型'}：$name，点一下去掉',
      excludeSemantics: true,
      child: IosCardPress(
        key: ValueKey('aip-compare-picked-${_keyOf(model)}'),
        onTap: () {
          Haptics.soft();
          setState(() => _picked = [..._picked]..removeAt(index));
          unawaited(_applyCompare());
        },
        haptics: false,
        pressedScale: 0.96,
        pressedBlendStrength: 0.12,
        baseColor: accent.withValues(alpha: 0.10),
        border: Border.all(color: accent.withValues(alpha: 0.55)),
        borderRadius: BorderRadius.circular(999),
        padding: const EdgeInsets.fromLTRB(7, 6, 9, 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              index == 0 ? '①' : '②',
              style: TextStyle(
                fontSize: 12,
                height: 1.2,
                fontWeight: AppFontWeights.semibold,
                color: accent,
              ),
            ),
            const SizedBox(width: 3),
            CurrentModelIcon(
              providerKey: model.providerKey,
              modelId: model.modelId,
              size: 20,
              iconScale: .62,
            ),
            const SizedBox(width: 6),
            Text(
              name,
              style: TextStyle(
                fontSize: 13,
                height: 1.2,
                fontWeight: AppFontWeights.semibold,
                color: accent,
              ),
            ),
            const SizedBox(width: 4),
            Icon(Lucide.X, size: 13, color: accent.withValues(alpha: 0.8)),
          ],
        ),
      ),
    );
  }

  Widget _doneBar() {
    final cs = Theme.of(context).colorScheme;
    final enabled = _picked.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
      child: Semantics(
        button: true,
        enabled: enabled,
        label: enabled ? '完成' : '请选择模型',
        excludeSemantics: true,
        child: IosCardPress(
          key: const ValueKey('aip-compare-done'),
          onTap: enabled ? () => Navigator.of(context).pop() : null,
          baseColor: enabled ? cs.primary : cs.onSurface.withValues(alpha: .3),
          pressedScale: 0.98,
          pressedBlendStrength: 0.14,
          borderRadius: BorderRadius.circular(14),
          padding: const EdgeInsets.symmetric(vertical: 13),
          child: Center(
            child: Text(
              !enabled
                  ? '请选择模型'
                  : _picked.length >= AipCompare.maxModels
                  ? '完成'
                  : '完成（只问一个）',
              style: TextStyle(
                fontSize: 15,
                fontWeight: AppFontWeights.semibold,
                color: cs.onPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _rowVisual(_Entry e, String currentKey, List<_Entry> all) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final selected = _isSelected(e, currentKey);
    // 两个型号显示出来的名字一样时（比如带日期和不带日期的），下面补一行模型 ID 以便区分
    final ambiguous = all.any((o) => o.key != e.key && o.name == e.name);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: IosCardPress(
        key: ValueKey('aip-model-${e.key}'),
        baseColor: selected
            ? cs.primary.withValues(alpha: 0.09)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        pressedBlendStrength: 0.10,
        haptics: false,
        padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
        onTap: () => _pick(e),
        onLongPress: () => _togglePin(e),
        child: Row(
          children: [
            CurrentModelIcon(
              providerKey: e.providerKey,
              modelId: e.id,
              size: 30,
              iconScale: .62,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    e.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: selected
                          ? AppFontWeights.semibold
                          : AppFontWeights.emphasis,
                      color: selected ? cs.primary : cs.onSurface,
                    ),
                  ),
                  if (ambiguous)
                    Text(
                      e.id,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurface.withValues(alpha: 0.5),
                      ),
                    ),
                ],
              ),
            ),
            if (selected)
              Padding(
                padding: const EdgeInsets.only(right: 2),
                child: Icon(
                  Lucide.Check,
                  key: ValueKey('aip-current-${e.key}'),
                  size: 18,
                  color: cs.primary,
                ),
              ),
            Builder(
              builder: (context) {
                final pinned = context.select<SettingsProvider, bool>(
                  (s) => s.isModelPinned(e.providerKey, e.id),
                );
                return Tooltip(
                  message: l10n.modelSelectSheetFavoriteTooltip,
                  excludeFromSemantics: true,
                  child: IosIconButton(
                    key: ValueKey('aip-pin-${e.key}'),
                    // 读屏要说清现在是哪种状态、点了会怎样
                    semanticLabel: pinned ? '已设为常用，点一下取消' : '未设为常用，点一下设为常用',
                    icon: pinned ? Lucide.Heart : Lucide.HeartOff,
                    size: 19,
                    color: pinned
                        ? cs.primary
                        : cs.onSurface.withValues(alpha: 0.35),
                    onTap: () => _togglePin(e),
                    padding: const EdgeInsets.all(8),
                    minSize: 44,
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 分类切换：一条分段控件，选中的那一格有个会滑动的底。
class _CategoryTabs extends StatelessWidget {
  const _CategoryTabs({
    required this.categories,
    required this.selectedId,
    required this.counts,
    required this.onSelect,
  });

  final List<AipModelCategory> categories;
  final String selectedId;
  final Map<String, int> counts;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Positioned.fill(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: ExcludeSemantics(child: _visual(context)),
        ),
      ),
      // 点击区域盖满整条（60 高），比看得见的分段条高一圈
      Positioned.fill(
        child: Row(
          children: [
            for (final c in categories)
              Expanded(
                child: Semantics(
                  button: true,
                  selected: c.id == selectedId,
                  label: '${c.label} ${counts[c.id] ?? 0} 个',
                  child: GestureDetector(
                    key: ValueKey('aip-category-${c.id}'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onSelect(c.id),
                  ),
                ),
              ),
          ],
        ),
      ),
    ],
  );

  Widget _visual(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final index = categories
        .indexWhere((c) => c.id == selectedId)
        .clamp(0, categories.length - 1);
    final n = categories.length;
    return Container(
      key: const ValueKey('aip-category-tabs'),
      height: 44,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: context.appColors.surfaceFill,
        borderRadius: BorderRadius.circular(13),
      ),
      child: Stack(
        children: [
          AnimatedAlign(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: Alignment(n == 1 ? 0 : -1 + 2 * index / (n - 1), 0),
            child: FractionallySizedBox(
              widthFactor: 1 / n,
              heightFactor: 1,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: isDark
                      ? cs.onSurface.withValues(alpha: 0.14)
                      : cs.surface,
                  borderRadius: BorderRadius.circular(10),
                  boxShadow: isDark
                      ? null
                      : [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.08),
                            blurRadius: 6,
                            offset: const Offset(0, 1),
                          ),
                        ],
                ),
              ),
            ),
          ),
          Row(
            children: [
              for (final c in categories)
                Expanded(
                  child: Semantics(
                    button: true,
                    selected: c.id == selectedId,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => onSelect(c.id),
                      child: Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            AnimatedDefaultTextStyle(
                              duration: const Duration(milliseconds: 160),
                              // 在当前字体上改粗细和颜色（不带上字体的话会掉回系统默认字体）
                              style: DefaultTextStyle.of(context).style
                                  .copyWith(
                                    fontSize: 14.5,
                                    fontWeight: c.id == selectedId
                                        ? AppFontWeights.semibold
                                        : AppFontWeights.emphasis,
                                    color: c.id == selectedId
                                        ? cs.onSurface
                                        : cs.onSurface.withValues(alpha: 0.6),
                                  ),
                              child: Text(c.label),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '${counts[c.id] ?? 0}',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurface.withValues(alpha: 0.4),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 列表往上滚时分类那一条停在顶上。
class _PinnedHeader extends SliverPersistentHeaderDelegate {
  _PinnedHeader({
    required this.height,
    required this.color,
    required this.child,
  });
  final double height;
  final Color color;
  final Widget child;

  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) => ColoredBox(color: color, child: child);

  @override
  bool shouldRebuild(covariant _PinnedHeader old) =>
      old.child != child || old.color != color || old.height != height;
}
