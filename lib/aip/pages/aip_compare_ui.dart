// “同时问两个模型”的回答区（规则在 lib/aip/aip_compare.dart）。
//
// 三种排法，包在消息列表里那条回答（选中的版本，完整的 ChatMessageWidget）外面：
//   标签切换（默认）：回答上方一排模型标签，标签上看得到谁还在写；点标签或左右滑切换。
//   上下卡片：每个模型一张卡，长回答先折叠，两张都使用完整消息视图。
//   左右两栏：屏幕够宽（横屏、平板）且正好两个模型时自动用。
// 切换 = 切版本 = 选哪个回答接着聊，走的是现有的“版本”机制。
//
// 没显示出来的那一路不驱动界面：标签排法下谁也不监听它的流式内容，只看“还在不在写”。
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/models/chat_message.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/services/chat/chat_service.dart';
import '../../core/services/haptics.dart';
import '../../core/services/model_spec/model_spec_resolver.dart';
import '../../features/chat/utils/thinking_tag_parser.dart';
import '../../features/home/controllers/streaming_content_notifier.dart';
import '../../features/home/widgets/model_icon.dart';
import '../../icons/lucide_adapter.dart';
import '../../shared/markdown/markdown_with_code_highlight.dart';
import '../../shared/widgets/ios_tactile.dart';
import '../../shared/widgets/snackbar.dart';
import '../../theme/app_font_weights.dart';
import '../aip_compare.dart';

/// 模型显示出来的名字（Claude Opus 5.5）。取不到设置时退回模型编号。
String aipCompareModelName(SettingsProvider? settings, AipModelRef model) {
  if (settings == null) return model.modelId;
  final config = settings.getProviderConfig(
    model.providerKey,
    defaultName: model.providerKey,
  );
  return ModelSpecResolver.instance.spec(config, model.modelId).displayName;
}

/// 一路回答现在的状态。
enum AipCompareLaneStatus { writing, done, failed }

/// 实际用哪种排法。
enum AipCompareArrangement { tabs, cards, columns }

/// 取另一个回答的正文、哪些回答没成功。默认从 ChatService 取；测试里换成假的。
abstract class AipCompareLoader {
  const AipCompareLoader();

  /// 这条回答的所有版本（带正文）。
  Future<List<ChatMessage>> versions(String conversationId, String groupId);

  /// [ids] 里哪些是“没成功”的（失败或被中断）。
  Future<Set<String>> failed(String conversationId, List<String> ids);
}

class _ServiceLoader extends AipCompareLoader {
  const _ServiceLoader(this.service);
  final ChatService service;

  @override
  Future<List<ChatMessage>> versions(String conversationId, String groupId) =>
      service.loadMessagesForGroups(conversationId, [groupId]);

  @override
  Future<Set<String>> failed(String conversationId, List<String> ids) =>
      service.loadFailedRevisionIds(conversationId, ids);
}

class AipCompareGroup extends StatefulWidget {
  const AipCompareGroup({
    super.key,
    required this.conversationId,
    required this.groupId,
    required this.tabs,
    required this.streamingIds,
    required this.child,
    required this.onSelectVersion,
    this.streamingContent,
    this.otherAnswerBuilder,
    this.onRestoreComparison,
    this.loader,
    this.arrangement,
    this.isLatest = false,
  });

  final String conversationId;
  final String groupId;

  /// 一个模型一个（[AipCompare.tabsFor]）。少于两个时原样显示 [child]。
  final List<AipCompareTab> tabs;

  /// 现在还在写的回答（含没显示出来的那一路）。
  final Set<String> streamingIds;

  /// 选中的那个回答：消息列表照常建出来的完整回答。
  final Widget child;

  /// 切到某个版本（= 选它接着聊）。
  final ValueChanged<int> onSelectVersion;

  /// 另一路还在写时，从这里拿它的实时内容（只有卡片 / 两栏排法用）。
  final StreamingContentNotifier? streamingContent;
  final Widget Function(ChatMessage message)? otherAnswerBuilder;
  final ValueChanged<ChatMessage>? onRestoreComparison;
  final AipCompareLoader? loader;

  /// 指定排法（测试、截图用）。不给就按设置和屏幕宽度定。
  final AipCompareArrangement? arrangement;

  /// 是不是对话里最后一条。标签下面那句“当前显示的回答会作为接着聊的上文”
  /// 只给最后一组、而且只在用户还没看过（没切过标签、没点掉）时显示。
  final bool isLatest;

  @override
  State<AipCompareGroup> createState() => _AipCompareGroupState();
}

class _AipCompareGroupState extends State<AipCompareGroup> {
  Set<String> _failed = const <String>{};
  Map<String, ChatMessage> _bodies = const <String, ChatMessage>{};

  /// 取的时候那一路还在写（取到的是半截）：写完、重新取到之前不能拿它当最终内容。
  Set<String> _staleBodies = const <String>{};

  /// 还在写的那几路最后一次的实时内容（写完那一刻到重新取到之间用它，免得闪回半截）。
  final Map<String, String> _lastStreamed = <String, String>{};
  final Map<String, (ValueNotifier<StreamingContentData>, VoidCallback)>
  _streamWatches = {};
  int _loadSerial = 0;
  String _loadedSignature = '';

  /// 切换时新内容从哪边滑进来（1 = 从右，-1 = 从左，0 = 不动）。
  int _slide = 0;

  AipCompareLoader? _loader(BuildContext context) {
    if (widget.loader != null) return widget.loader;
    try {
      return _ServiceLoader(context.read<ChatService>());
    } catch (_) {
      return null;
    }
  }

  AipCompareArrangement _arrangement(BuildContext context) {
    final forced = widget.arrangement;
    if (forced != null) return forced;
    final size = MediaQuery.sizeOf(context);
    if (widget.tabs.length == AipCompare.maxModels &&
        (size.width >= AipCompare.sideBySideMinWidth ||
            size.width > size.height && size.width >= 480)) {
      return AipCompareArrangement.columns;
    }
    final layout = context.select<SettingsProvider?, AipCompareLayout>(
      (s) => s?.aipCompareLayout ?? AipCompareLayout.tabs,
    );
    return layout == AipCompareLayout.cards
        ? AipCompareArrangement.cards
        : AipCompareArrangement.tabs;
  }

  /// 标签、谁在写变了才重新取（流式内容更新不会走到这里）。
  String _signature(AipCompareArrangement arrangement) => [
    arrangement.name,
    for (final t in widget.tabs)
      '${t.message.id}:${widget.streamingIds.contains(t.message.id) ? 1 : 0}'
          ':${t.selected ? 1 : 0}',
  ].join('|');

  void _watchStreams() {
    final notifier = widget.streamingContent;
    if (notifier == null) return;
    for (final t in widget.tabs) {
      final id = t.message.id;
      if (t.selected ||
          !widget.streamingIds.contains(id) ||
          _streamWatches.containsKey(id) ||
          !notifier.hasNotifier(id)) {
        continue;
      }
      final n = notifier.getNotifier(id);
      void listener() {
        final content = n.value.content;
        if (content.isNotEmpty) _lastStreamed[id] = content;
      }

      listener();
      n.addListener(listener);
      _streamWatches[id] = (n, listener);
    }
  }

  @override
  void dispose() {
    for (final (n, listener) in _streamWatches.values) {
      try {
        n.removeListener(listener);
      } catch (_) {
        // 那一路写完时通知器可能已经释放了
      }
    }
    _streamWatches.clear();
    super.dispose();
  }

  void _maybeLoad(AipCompareArrangement arrangement) {
    _watchStreams();
    final signature = _signature(arrangement);
    if (signature == _loadedSignature) return;
    _loadedSignature = signature;
    final loader = _loader(context);
    if (loader == null) return;
    final serial = ++_loadSerial;
    final writingAtLoad = {...widget.streamingIds};
    final settled = [
      for (final t in widget.tabs)
        if (!widget.streamingIds.contains(t.message.id)) t.message.id,
    ];
    final needBodies =
        arrangement != AipCompareArrangement.tabs &&
        widget.tabs.any((t) => !t.selected);
    unawaited(() async {
      // 取失败了再试一次（不然写完的那一路会一直显示半截）
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final failed = settled.isEmpty
              ? const <String>{}
              : await loader.failed(widget.conversationId, settled);
          final versions = needBodies
              ? await loader.versions(widget.conversationId, widget.groupId)
              : const <ChatMessage>[];
          if (!mounted || serial != _loadSerial) return;
          for (final message in versions) {
            if (widget.tabs.any(
              (t) => !t.selected && t.message.id == message.id,
            )) {
              widget.onRestoreComparison?.call(message);
            }
          }
          setState(() {
            _failed = failed;
            if (needBodies) {
              _bodies = {for (final v in versions) v.id: v};
              _staleBodies = {
                for (final v in versions)
                  if (writingAtLoad.contains(v.id)) v.id,
              };
            }
          });
          return;
        } catch (_) {
          // 取不到：等一下再试一次；还不行就当作没有（标签不显示“没成功”，另一张卡显示占位）
          if (attempt == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 400));
            if (!mounted || serial != _loadSerial) return;
          }
        }
      }
    }());
  }

  AipCompareLaneStatus _statusOf(AipCompareTab tab) {
    if (widget.streamingIds.contains(tab.message.id)) {
      return AipCompareLaneStatus.writing;
    }
    return _failed.contains(tab.message.id)
        ? AipCompareLaneStatus.failed
        : AipCompareLaneStatus.done;
  }

  void _select(int index) {
    final tabs = widget.tabs;
    if (index < 0 || index >= tabs.length || tabs[index].selected) return;
    final from = tabs.indexWhere((t) => t.selected);
    Haptics.soft();
    setState(() => _slide = index >= from ? 1 : -1);
    _hintSeen();
    widget.onSelectVersion(tabs[index].version);
  }

  void _hintSeen() {
    final settings = Provider.of<SettingsProvider?>(context, listen: false);
    if (settings != null) unawaited(settings.markAipCompareHintSeen());
  }

  /// 对比回答旁边的小按钮：标签 ↔ 上下卡片，立即生效并记住（和“Pilot 配置”里是同一项）。
  void _setLayout(SettingsProvider? settings, AipCompareLayout layout) {
    if (settings == null || settings.aipCompareLayout == layout) return;
    Haptics.soft();
    unawaited(settings.setAipCompareLayout(layout));
  }

  @override
  Widget build(BuildContext context) {
    final tabs = widget.tabs;
    if (tabs.length < 2) return widget.child;
    final arrangement = _arrangement(context);
    _maybeLoad(arrangement);
    final settings = context.watch<SettingsProvider?>();
    final theme = Theme.of(context);
    final views = [
      for (final tab in tabs)
        _TabView(
          tab: tab,
          fullName: aipCompareModelName(settings, (
            providerKey: tab.providerKey,
            modelId: tab.modelId,
          )),
          accent: AipCompare.accent(
            (providerKey: tab.providerKey, modelId: tab.modelId),
            brightness: theme.brightness,
            fallback: theme.colorScheme.primary,
          ),
          status: _statusOf(tab),
        ),
    ];
    final selectedIndex = tabs.indexWhere((t) => t.selected);
    final selectedId = selectedIndex < 0 ? '' : tabs[selectedIndex].message.id;

    switch (arrangement) {
      case AipCompareArrangement.tabs:
        return Column(
          key: const ValueKey('aip-compare-tabs-layout'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
              child: Row(
                children: [
                  Expanded(
                    child: _CompareTabBar(views: views, onSelect: _select),
                  ),
                  if (settings != null) ...[
                    const SizedBox(width: 6),
                    _LayoutToggle(
                      key: const ValueKey('aip-compare-layout-toggle'),
                      label: AipCompare.layoutToggleToCards,
                      icon: Lucide.Rows2,
                      semanticLabel: AipCompare.layoutToggleToCardsSemantic,
                      onTap: () =>
                          _setLayout(settings, AipCompareLayout.cards),
                    ),
                  ],
                ],
              ),
            ),
            if (widget.isLatest && !(settings?.aipCompareHintSeen ?? true))
              _ContinueHint(onDismiss: _hintSeen),
            _SwipeSwitch(
              canGoNext: selectedIndex >= 0 && selectedIndex < tabs.length - 1,
              canGoPrevious: selectedIndex > 0,
              onNext: () => _select(selectedIndex + 1),
              onPrevious: () => _select(selectedIndex - 1),
              child: _SlideIn(
                key: const ValueKey('aip-compare-answer'),
                token: selectedId,
                direction: _slide,
                child: widget.child,
              ),
            ),
          ],
        );
      case AipCompareArrangement.cards:
        return Padding(
          key: const ValueKey('aip-compare-cards-layout'),
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (settings != null)
                Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: _LayoutToggle(
                      key: const ValueKey('aip-compare-layout-toggle'),
                      label: AipCompare.layoutToggleToTabs,
                      icon: Lucide.Columns2,
                      semanticLabel: AipCompare.layoutToggleToTabsSemantic,
                      onTap: () => _setLayout(settings, AipCompareLayout.tabs),
                    ),
                  ),
                ),
              for (final (index, view) in views.indexed) ...[
                if (index > 0) const SizedBox(height: 10),
                _AnswerCard(
                  key: ValueKey('aip-compare-card-${view.tab.key}'),
                  view: view,
                  collapsible: true,
                  onUse: () => _select(index),
                  body: _bodyFor(view),
                  text: _textFor(view),
                ),
              ],
            ],
          ),
        );
      case AipCompareArrangement.columns:
        return Padding(
          key: const ValueKey('aip-compare-columns-layout'),
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (index, view) in views.indexed) ...[
                if (index > 0) const SizedBox(width: 10),
                Expanded(
                  child: _AnswerCard(
                    key: ValueKey('aip-compare-column-${view.tab.key}'),
                    view: view,
                    collapsible: false,
                    onUse: () => _select(index),
                    body: _bodyFor(view),
                    text: _textFor(view),
                  ),
                ),
              ],
            ],
          ),
        );
    }
  }

  /// The inactive lane uses its own persisted reasoning, tools and stream.
  Widget _bodyFor(_TabView view) {
    if (view.tab.selected) return AipCompareCardScope(child: widget.child);
    final builder = widget.otherAnswerBuilder;
    final id = view.tab.message.id;
    final writing = view.status == AipCompareLaneStatus.writing;
    var message = _bodies[id] ?? (writing ? view.tab.message : null);
    // 刚写完、新内容还没取到：手里的是写到一半时取的，用最后一次实时内容顶上，不闪回半截
    if (!writing && message != null && _staleBodies.contains(id)) {
      final last = _lastStreamed[id];
      if (last != null && last.length >= message.content.length) {
        message = message.copyWith(content: last);
      }
    }
    if (builder != null && message != null) {
      return AipCompareCardScope(
        key: ValueKey('aip-compare-other-$id'),
        child: builder(message.copyWith(isStreaming: writing)),
      );
    }
    return _OtherAnswerBody(
      key: ValueKey('aip-compare-other-${view.tab.message.id}'),
      messageId: view.tab.message.id,
      conversationId: widget.conversationId,
      loaded: _bodies[view.tab.message.id],
      writing: view.status == AipCompareLaneStatus.writing,
      streamingContent: widget.streamingContent,
    );
  }

  /// 给“复制”和“多少字”用的文字。选中的那个回答自己带复制按钮，这里不管。
  String? _textFor(_TabView view) {
    if (view.tab.selected || widget.otherAnswerBuilder != null) return null;
    final loaded = _bodies[view.tab.message.id];
    return loaded == null ? null : aipCompareVisibleText(loaded.content);
  }
}

/// 横屏两栏时每一栏最多多高：可用高度（屏幕减去键盘和系统栏）的大约 3/4，
/// 键盘弹出来时也至少留 160（栏里自己滚，滚到头交给外层列表）。
double aipCompareColumnMaxHeight(double available) =>
    (available * 0.75).clamp(160.0, 900.0);

/// 去掉思考标签之后给人看的正文。
String aipCompareVisibleText(String content) =>
    ThinkingTagParser.parseWithRanges(content).visibleContent.trim();

class _TabView {
  const _TabView({
    required this.tab,
    required this.fullName,
    required this.accent,
    required this.status,
  });
  final AipCompareTab tab;
  final String fullName;
  final Color accent;
  final AipCompareLaneStatus status;

  AipModelRef get model => (providerKey: tab.providerKey, modelId: tab.modelId);
  String get shortName =>
      AipCompare.shortName(model, fullName) +
      AipCompare.ordinalMark(tab.ordinal, tab.count);
}

// ------------------------------------------------------------------ 标签排

/// 回答上方的一排模型标签。
class _CompareTabBar extends StatelessWidget {
  const _CompareTabBar({required this.views, required this.onSelect});

  final List<_TabView> views;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final children = [
      for (final (index, view) in views.indexed)
        _TabPill(view: view, onTap: () => onSelect(index)),
    ];
    // 两三个：平分一行；再多（事后又让别的模型答过）就横向滚动
    if (children.length <= 3) {
      return Row(
        key: const ValueKey('aip-compare-tabbar'),
        children: [
          for (final (index, child) in children.indexed) ...[
            if (index > 0) const SizedBox(width: 8),
            Expanded(child: child),
          ],
        ],
      );
    }
    return SingleChildScrollView(
      key: const ValueKey('aip-compare-tabbar'),
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final (index, child) in children.indexed) ...[
            if (index > 0) const SizedBox(width: 8),
            child,
          ],
        ],
      ),
    );
  }
}

/// 对比回答旁边的小切换按钮：标签 ↔ 上下卡片（和“Pilot 配置”里是同一项）。
class _LayoutToggle extends StatelessWidget {
  const _LayoutToggle({
    super.key,
    required this.label,
    required this.icon,
    required this.semanticLabel,
    required this.onTap,
  });
  final String label;
  final IconData icon;
  final String semanticLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = cs.onSurface.withValues(alpha: 0.62);
    return Semantics(
      button: true,
      label: semanticLabel,
      excludeSemantics: true,
      child: IosCardPress(
        onTap: onTap,
        haptics: false,
        pressedScale: 0.96,
        pressedBlendStrength: 0.10,
        borderRadius: BorderRadius.circular(12),
        baseColor: Colors.transparent,
        border: Border.all(
          width: 1,
          color: cs.outlineVariant.withValues(alpha: 0.55),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 3),
            Text(
              label,
              maxLines: 1,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.2,
                fontWeight: AppFontWeights.medium,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TabPill extends StatelessWidget {
  const _TabPill({required this.view, required this.onTap});
  final _TabView view;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final selected = view.tab.selected;
    final accent = view.accent;
    final statusLabel = switch (view.status) {
      AipCompareLaneStatus.writing => AipCompare.statusWriting,
      AipCompareLaneStatus.failed => AipCompare.statusFailed,
      AipCompareLaneStatus.done => '',
    };
    return Semantics(
      button: true,
      selected: selected,
      label: [view.fullName, if (statusLabel.isNotEmpty) statusLabel].join('，'),
      excludeSemantics: true,
      child: IosCardPress(
        key: ValueKey('aip-compare-tab-${view.tab.key}'),
        onTap: onTap,
        haptics: false,
        pressedScale: 0.97,
        pressedBlendStrength: 0.10,
        duration: const Duration(milliseconds: 160),
        borderRadius: BorderRadius.circular(12),
        baseColor: selected
            ? accent.withValues(alpha: 0.11)
            : Colors.transparent,
        border: Border.all(
          width: selected ? 1.4 : 1,
          color: selected
              ? accent.withValues(alpha: 0.85)
              : cs.outlineVariant.withValues(alpha: 0.55),
        ),
        // 胶囊本身 40 高，上下各留一点外边距由父级给；点击区域够大
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            CurrentModelIcon(
              providerKey: view.tab.providerKey,
              modelId: view.tab.modelId,
              size: 20,
              iconScale: .62,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                view.shortName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.2,
                  fontWeight: selected
                      ? AppFontWeights.semibold
                      : AppFontWeights.medium,
                  color: selected
                      ? accent
                      : cs.onSurface.withValues(alpha: 0.66),
                ),
              ),
            ),
            const SizedBox(width: 6),
            _StatusMark(status: view.status, accent: accent, dim: !selected),
          ],
        ),
      ),
    );
  }
}

/// 标签右边的小状态：三个跳动的点 = 还在写；对勾 = 写完了；感叹号 = 没成功。
class _StatusMark extends StatelessWidget {
  const _StatusMark({
    required this.status,
    required this.accent,
    this.dim = false,
  });
  final AipCompareLaneStatus status;
  final Color accent;
  final bool dim;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final Widget mark = switch (status) {
      AipCompareLaneStatus.writing => _WritingDots(
        key: const ValueKey('aip-compare-writing'),
        color: accent,
      ),
      AipCompareLaneStatus.failed => Icon(
        Lucide.CircleAlert,
        key: const ValueKey('aip-compare-failed'),
        size: 14,
        color: cs.error,
      ),
      AipCompareLaneStatus.done => Icon(
        Lucide.Check,
        key: const ValueKey('aip-compare-done'),
        size: 14,
        color: accent.withValues(alpha: dim ? 0.55 : 0.9),
      ),
    };
    return SizedBox(
      width: 18,
      height: 14,
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 180),
        switchInCurve: Curves.easeOutCubic,
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.7, end: 1).animate(animation),
            child: child,
          ),
        ),
        child: Center(key: ValueKey<AipCompareLaneStatus>(status), child: mark),
      ),
    );
  }
}

class _WritingDots extends StatefulWidget {
  const _WritingDots({super.key, required this.color});
  final Color color;

  @override
  State<_WritingDots> createState() => _WritingDotsState();
}

class _WritingDotsState extends State<_WritingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 系统开了“减少动态效果”就不跳
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller,
    builder: (context, _) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < 3; i++)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 1.2),
            child: Opacity(
              opacity: _controller.isAnimating
                  ? 0.3 + 0.7 * _pulse((_controller.value - i * 0.18) % 1.0)
                  : 0.8,
              child: Container(
                width: 3.6,
                height: 3.6,
                decoration: BoxDecoration(
                  color: widget.color,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ),
      ],
    ),
  );

  static double _pulse(double t) {
    // 前 40% 亮起再落下，其余时间暗着
    if (t > 0.4) return 0;
    final x = t / 0.4;
    return x < 0.5 ? x * 2 : (1 - x) * 2;
  }
}

class _ContinueHint extends StatelessWidget {
  const _ContinueHint({this.onDismiss});
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      key: const ValueKey('aip-compare-continue-hint'),
      padding: const EdgeInsets.fromLTRB(16, 4, 6, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              AipCompare.continueHint,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.55),
              ),
            ),
          ),
          IosIconButton(
            icon: Lucide.X,
            size: 14,
            minSize: 36,
            semanticLabel: '知道了，不再提示',
            color: cs.onSurface.withValues(alpha: 0.45),
            onTap: onDismiss,
          ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------------ 左右滑

/// 回答区左右滑用的识别器。三条规矩：
///   1. 只在“那个方向还有回答”时才接手：已经是第一个回答时往右滑不归它，留给侧边栏；
///   2. 手指落在可以横向滚动的东西上（代码块、宽表格）时不参与，让它自己滚；
///   3. 回答里的文字选择区域也在等横向拖动，而且它在更里面、同一个门槛下总是它赢
///      （安卓上 SelectableRegion 的 eagerVictoryOnDrag）。所以这里比系统的拖动门槛
///      早一点接手，但要求明显是横着划（横向位移至少是纵向的两倍），免得上下滚动时误判。
class _DirectionalSwipeRecognizer extends HorizontalDragGestureRecognizer {
  _DirectionalSwipeRecognizer({
    required this.allowNext,
    required this.allowPrevious,
    required this.boundary,
  });

  /// 往左滑（看下一个）/ 往右滑（看上一个）要不要接。
  bool allowNext;
  bool allowPrevious;

  /// 回答区自己的渲染对象：只看它里面有没有横向滚动的东西。
  RenderObject? Function() boundary;

  double _dx = 0;
  double _dy = 0;

  @override
  bool isPointerAllowed(PointerEvent event) {
    if (!super.isPointerAllowed(event)) return false;
    return !(event is PointerDownEvent && _overHorizontalScroller(event));
  }

  bool _overHorizontalScroller(PointerDownEvent event) {
    final self = boundary();
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, event.position, event.viewId);
    // 命中路径从最里面往外排；走到回答区自己就停
    for (final entry in result.path) {
      final target = entry.target;
      if (identical(target, self)) break;
      if (target is RenderViewportBase) {
        if (axisDirectionToAxis(target.axisDirection) == Axis.horizontal) {
          return true;
        }
      } else if (target is RenderAbstractViewport && target is RenderBox) {
        // 单个孩子的滚动区域（代码块用的那种）：孩子比它宽 = 能横向滚
        var wider = false;
        final viewport = target as RenderBox;
        viewport.visitChildren((child) {
          if (child is RenderBox &&
              child.hasSize &&
              viewport.hasSize &&
              child.size.width > viewport.size.width + 0.5) {
            wider = true;
          }
        });
        if (wider) return true;
      }
    }
    return false;
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _dx = 0;
    _dy = 0;
    super.addAllowedPointer(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) {
      _dx += event.delta.dx;
      _dy += event.delta.dy;
    }
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) {
    return aipCompareSwipeAccepts(
      dx: _dx,
      dy: _dy,
      touchSlop: computeHitSlop(pointerDeviceKind, gestureSettings),
      allowNext: allowNext,
      allowPrevious: allowPrevious,
    );
  }
}

/// 回答区的左右滑要不要接手这次拖动（手指已经移动了 [dx]、[dy]）：
/// 横向超过系统拖动门槛的六成、而且横向位移至少是纵向的两倍，并且那个方向还有回答。
@visibleForTesting
bool aipCompareSwipeAccepts({
  required double dx,
  required double dy,
  required double touchSlop,
  required bool allowNext,
  required bool allowPrevious,
}) {
  if (dx.abs() < touchSlop * 0.6 || dx.abs() < dy.abs() * 2) return false;
  return dx < 0 ? allowNext : allowPrevious;
}

class _SwipeSwitch extends StatefulWidget {
  const _SwipeSwitch({
    required this.canGoNext,
    required this.canGoPrevious,
    required this.onNext,
    required this.onPrevious,
    required this.child,
  });
  final bool canGoNext;
  final bool canGoPrevious;
  final VoidCallback onNext;
  final VoidCallback onPrevious;
  final Widget child;

  @override
  State<_SwipeSwitch> createState() => _SwipeSwitchState();
}

class _SwipeSwitchState extends State<_SwipeSwitch> {
  double _dragged = 0;

  void _end(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    final dragged = _dragged;
    _dragged = 0;
    // 拖得够远（松手时没有明显往回甩），或者朝那个方向甩一下
    final goNext =
        (dragged < -72 && velocity < 260) || (velocity < -260 && dragged < 0);
    final goPrevious =
        (dragged > 72 && velocity > -260) || (velocity > 260 && dragged > 0);
    if (goNext && widget.canGoNext) {
      widget.onNext();
    } else if (goPrevious && widget.canGoPrevious) {
      widget.onPrevious();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.canGoNext && !widget.canGoPrevious) return widget.child;
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: <Type, GestureRecognizerFactory>{
        _DirectionalSwipeRecognizer:
            GestureRecognizerFactoryWithHandlers<_DirectionalSwipeRecognizer>(
              () => _DirectionalSwipeRecognizer(
                allowNext: widget.canGoNext,
                allowPrevious: widget.canGoPrevious,
                boundary: () => mounted ? context.findRenderObject() : null,
              ),
              (recognizer) {
                recognizer
                  ..allowNext = widget.canGoNext
                  ..allowPrevious = widget.canGoPrevious
                  ..onStart = ((_) => _dragged = 0)
                  ..onUpdate = ((d) => _dragged += d.primaryDelta ?? 0)
                  ..onEnd = _end
                  ..onCancel = (() => _dragged = 0);
              },
            ),
      },
      child: widget.child,
    );
  }
}

/// 切换后新内容轻轻滑入、淡入（[token] 变了才播一次）。不保留旧内容，不会出现两份回答叠在一起。
class _SlideIn extends StatefulWidget {
  const _SlideIn({
    super.key,
    required this.token,
    required this.direction,
    required this.child,
  });
  final String token;
  final int direction;
  final Widget child;

  @override
  State<_SlideIn> createState() => _SlideInState();
}

class _SlideInState extends State<_SlideIn>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
    value: 1,
  );
  late final Animation<double> _curve = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );
  int _direction = 0;

  @override
  void didUpdateWidget(covariant _SlideIn oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.token != widget.token && widget.direction != 0) {
      _direction = widget.direction;
      if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
        _controller.value = 1;
      } else {
        _controller.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _curve,
    child: widget.child,
    builder: (context, child) {
      final t = _curve.value;
      if (t >= 1) return child!;
      return Opacity(
        opacity: 0.35 + 0.65 * t,
        child: Transform.translate(
          offset: Offset(14.0 * _direction * (1 - t), 0),
          child: child,
        ),
      );
    },
  );
}

// ------------------------------------------------------------------ 卡片 / 两栏

class _AnswerCard extends StatefulWidget {
  const _AnswerCard({
    super.key,
    required this.view,
    required this.collapsible,
    required this.onUse,
    required this.body,
    required this.text,
  });
  final _TabView view;
  final bool collapsible;
  final VoidCallback onUse;
  final Widget body;

  /// 没选中的那张卡的文字（复制用）；选中的是 null。
  final String? text;

  @override
  State<_AnswerCard> createState() => _AnswerCardState();
}

class _AnswerCardState extends State<_AnswerCard> {
  /// 栏内滚到头以后手指还在拖：把多出来的量交给外层的聊天列表。
  bool _handOffOverscroll(OverscrollNotification n) {
    if (n.depth != 0 || n.dragDetails == null) return false;
    final outer = Scrollable.maybeOf(context);
    if (outer == null) return false;
    final position = outer.position;
    final inner = n.metrics.axisDirection;
    final same =
        axisDirectionIsReversed(inner) ==
        axisDirectionIsReversed(position.axisDirection);
    final delta = same ? n.overscroll : -n.overscroll;
    final target = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (target != position.pixels) position.jumpTo(target);
    return true;
  }

  bool _expanded = false;
  bool _overflowing = false;
  final ScrollController _scroll = ScrollController();

  /// 卡片顶边在屏幕上的位置（用来在展开 / 收起前后对齐，别让页面乱跳）。
  double? _cardTop() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero).dy;
  }

  /// 展开 / 收起：记下点之前卡片顶边的位置，布局完把外层列表的滚动位置补回来，
  /// 让被点的这张卡（连同标题）停在原地，而不是展开往下撑、收起往上缩时整页跟着跳。
  void _toggleExpanded() {
    final before = _cardTop();
    final outer = Scrollable.maybeOf(context);
    setState(() => _expanded = !_expanded);
    if (before == null || outer == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final after = _cardTop();
      if (after == null || !outer.position.hasPixels) return;
      final delta = after - before;
      if (delta.abs() < 0.5) return;
      final position = outer.position;
      final target = (position.pixels + delta).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((target - position.pixels).abs() > 0.5) position.jumpTo(target);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  bool _onMetrics(ScrollMetricsNotification notification) {
    final overflowing = notification.metrics.maxScrollExtent > 0.5;
    final writing = widget.view.status == AipCompareLaneStatus.writing;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (overflowing != _overflowing) {
        setState(() => _overflowing = overflowing);
      }
      // 还在写：折叠着也跟着露出最新的几行
      if (writing && !_expanded && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      } else if (!writing && !_expanded && _scroll.hasClients) {
        if (_scroll.offset != 0) _scroll.jumpTo(0);
      }
    });
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final view = widget.view;
    final selected = view.tab.selected;
    final writing = view.status == AipCompareLaneStatus.writing;
    final collapsed = widget.collapsible && !_expanded;

    Widget body = widget.body;
    if (widget.collapsible) {
      body = NotificationListener<ScrollMetricsNotification>(
        onNotification: _onMetrics,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: collapsed
                ? AipCompare.cardCollapsedHeight
                : double.infinity,
          ),
          child: collapsed
              ? SingleChildScrollView(
                  controller: _scroll,
                  physics: const NeverScrollableScrollPhysics(),
                  child: body,
                )
              : body,
        ),
      );
      if (collapsed && _overflowing) {
        // 折叠处渐隐（盖在任何背景上都成立，不用知道背景色）
        body = ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (rect) => LinearGradient(
            begin: writing ? Alignment.bottomCenter : Alignment.topCenter,
            end: writing ? Alignment.topCenter : Alignment.bottomCenter,
            colors: const [Colors.white, Colors.white, Colors.transparent],
            stops: const [0, 0.72, 1],
          ).createShader(rect),
          child: body,
        );
      }
    }

    if (!widget.collapsible) {
      final media = MediaQuery.of(context);
      final available =
          media.size.height - media.viewInsets.bottom - media.padding.vertical;
      body = ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: aipCompareColumnMaxHeight(available),
        ),
        // 栏里滚到顶 / 到底还接着拖：交给外面的聊天列表接着滚
        child: NotificationListener<OverscrollNotification>(
          onNotification: _handOffOverscroll,
          child: SingleChildScrollView(
            key: PageStorageKey('aip-lane-${view.tab.message.id}'),
            controller: _scroll,
            primary: false,
            physics: const ClampingScrollPhysics(),
            child: body,
          ),
        ),
      );
    }

    final text = widget.text;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: selected
            ? view.accent.withValues(alpha: 0.045)
            : Colors.transparent,
        border: Border.all(
          width: selected ? 1.4 : 1,
          color: selected
              ? view.accent.withValues(alpha: 0.8)
              : cs.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 4, 0),
            child: Row(
              children: [
                CurrentModelIcon(
                  providerKey: view.tab.providerKey,
                  modelId: view.tab.modelId,
                  size: 20,
                  iconScale: .62,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          view.fullName +
                              AipCompare.ordinalMark(
                                view.tab.ordinal,
                                view.tab.count,
                              ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: AppFontWeights.semibold,
                            color: view.accent,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      _StatusMark(status: view.status, accent: view.accent),
                    ],
                  ),
                ),
                if (selected)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 11,
                    ),
                    child: Text(
                      AipCompare.usingThis,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurface.withValues(alpha: 0.55),
                      ),
                    ),
                  )
                else
                  _TextAction(
                    key: ValueKey('aip-compare-use-${view.tab.key}'),
                    label: AipCompare.useThis,
                    color: cs.primary,
                    onTap: widget.onUse,
                  ),
              ],
            ),
          ),
          // Only the standalone Markdown fallback needs extra padding.
          Padding(
            padding: widget.body is AipCompareCardScope
                ? EdgeInsets.zero
                : const EdgeInsets.fromLTRB(12, 2, 12, 4),
            child: body,
          ),
          if ((widget.collapsible && (_overflowing || _expanded)) ||
              (text != null && text.isNotEmpty))
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 2),
              child: Row(
                children: [
                  if (widget.collapsible && (_overflowing || _expanded))
                    _TextAction(
                      key: ValueKey('aip-compare-expand-${view.tab.key}'),
                      label: _expanded
                          ? AipCompare.collapse
                          : text != null && text.isNotEmpty
                          ? '${AipCompare.expand} · ${_count(text.length)} 字'
                          : AipCompare.expand,
                      icon: _expanded ? Lucide.ChevronUp : Lucide.ChevronDown,
                      color: cs.onSurface.withValues(alpha: 0.7),
                      onTap: _toggleExpanded,
                    ),
                  const Spacer(),
                  if (text != null && text.isNotEmpty)
                    IosIconButton(
                      key: ValueKey('aip-compare-copy-${view.tab.key}'),
                      icon: Lucide.Copy,
                      size: 16,
                      minSize: 40,
                      semanticLabel: '复制 ${view.fullName} 的回答',
                      color: cs.onSurface.withValues(alpha: 0.8),
                      onTap: () async {
                        await Clipboard.setData(ClipboardData(text: text));
                        if (!context.mounted) return;
                        showAppSnackBar(
                          context,
                          message: '已复制 ${view.fullName} 的回答',
                          type: NotificationType.success,
                        );
                      },
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  static String _count(int n) {
    final s = n.toString();
    final out = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) out.write(',');
      out.write(s[i]);
    }
    return out.toString();
  }
}

class _TextAction extends StatelessWidget {
  const _TextAction({
    super.key,
    required this.label,
    required this.color,
    required this.onTap,
    this.icon,
  });
  final String label;
  final Color color;
  final VoidCallback onTap;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: label,
    excludeSemantics: true,
    child: IosCardPress(
      onTap: onTap,
      pressedScale: 0.97,
      pressedBlendStrength: 0.12,
      baseColor: Colors.transparent,
      borderRadius: BorderRadius.circular(10),
      // 文字本身矮，上下垫够 40 的点击高度
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 11),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: AppFontWeights.semibold,
              color: color,
            ),
          ),
          if (icon != null) ...[
            const SizedBox(width: 2),
            Icon(icon, size: 14, color: color),
          ],
        ],
      ),
    ),
  );
}

/// 没选中的那个回答的正文：写完了用落库的内容，还在写就跟着流式内容走。
class _OtherAnswerBody extends StatelessWidget {
  const _OtherAnswerBody({
    super.key,
    required this.messageId,
    required this.conversationId,
    required this.loaded,
    required this.writing,
    required this.streamingContent,
  });
  final String messageId;
  final String conversationId;
  final ChatMessage? loaded;
  final bool writing;
  final StreamingContentNotifier? streamingContent;

  @override
  Widget build(BuildContext context) {
    final notifier = streamingContent;
    if (writing && notifier != null) {
      return ValueListenableBuilder<StreamingContentData>(
        valueListenable: notifier.getNotifier(messageId),
        builder: (context, data, _) => _render(
          context,
          data.content.isNotEmpty ? data.content : (loaded?.content ?? ''),
        ),
      );
    }
    return _render(context, loaded?.content ?? '');
  }

  Widget _render(BuildContext context, String content) {
    final cs = Theme.of(context).colorScheme;
    final text = aipCompareVisibleText(content);
    if (text.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          writing
              ? AipCompare.statusWriting
              : loaded == null
              ? '…'
              : '（这个回答没有内容）',
          style: TextStyle(
            fontSize: 13.5,
            color: cs.onSurface.withValues(alpha: 0.5),
          ),
        ),
      );
    }
    return MarkdownWithCodeHighlight(
      text: text,
      streaming: writing,
      conversationId: conversationId,
      detailsStateKey: 'aip-compare-$messageId',
    );
  }
}
