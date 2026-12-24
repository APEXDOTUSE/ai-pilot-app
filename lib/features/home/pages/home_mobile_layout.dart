// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-24. See MODIFICATIONS.md.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:provider/provider.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'dart:ui' as ui;

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/interactive_drawer.dart';
import '../widgets/side_drawer.dart';
import '../widgets/conversation_title_builder.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../core/providers/user_provider.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/services/haptics.dart';
import '../../../shared/animations/widgets.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../chat/widgets/frosted/chat_frosted_backdrop.dart';
import '../../chat/widgets/chat_assistant_background.dart';
import '../widgets/assistant_avatar.dart';
import '../widgets/assistant_entry_actions.dart';
import 'package:Kelivo/theme/app_font_weights.dart';

/// Mobile layout scaffold for the home page
/// This widget handles only the structural layout - AppBar, drawer, body structure
/// All message list rendering and input bar logic remain in home_page.dart
class HomeMobileScaffold extends StatelessWidget {
  const HomeMobileScaffold({
    super.key,
    required this.scaffoldKey,
    required this.drawerController,
    required this.assistantPickerCloseTick,
    required this.loadingConversationIds,
    required this.conversationId,
    required this.providerName,
    required this.modelDisplay,
    this.modelStrengthLabel,
    required this.onToggleDrawer,
    required this.onDismissKeyboard,
    required this.onSelectConversation,
    required this.onNewConversation,
    required this.onOpenMiniMap,
    required this.onCreateNewConversation,
    required this.onToggleTemporaryConversation,
    required this.onSelectModel,
    required this.canToggleTemporaryConversation,
    required this.temporaryConversationEnabled,
    required this.globalSearchMode,
    required this.globalSearchQuery,
    required this.onGlobalSearchQueryChanged,
    required this.onEnterGlobalSearch,
    required this.onExitGlobalSearch,
    required this.onOpenGlobalSearchResult,
    this.appBarOverride,
    required this.body,
  });

  final GlobalKey<ScaffoldState> scaffoldKey;
  final InteractiveDrawerController drawerController;
  final ValueNotifier<int> assistantPickerCloseTick;
  final Set<String> loadingConversationIds;
  final String? conversationId;
  final String? providerName;
  final String? modelDisplay;

  /// AI Pilot（0.2.10）：标题栏第二行显示的“模型名 · 强度”（如 Claude Opus 5.5 · 高），
  /// 后面带一个 ▾，点一下打开模型 + 思考强度面板。为空时沿用原来的“模型名 (服务商)”。
  final String? modelStrengthLabel;
  final VoidCallback onToggleDrawer;
  final VoidCallback onDismissKeyboard;
  final void Function(String id) onSelectConversation;
  final VoidCallback onNewConversation;
  final VoidCallback onOpenMiniMap;
  final Future<void> Function() onCreateNewConversation;
  final Future<void> Function() onToggleTemporaryConversation;
  final VoidCallback onSelectModel;
  final bool canToggleTemporaryConversation;
  final bool temporaryConversationEnabled;
  final bool globalSearchMode;
  final String globalSearchQuery;
  final ValueChanged<String> onGlobalSearchQueryChanged;
  final VoidCallback onEnterGlobalSearch;
  final VoidCallback onExitGlobalSearch;
  final Future<void> Function(
    String conversationId,
    String messageId,
    String? surfaceKey,
  )
  onOpenGlobalSearchResult;
  final PreferredSizeWidget? appBarOverride;
  final Widget body;

  /// AI Pilot（0.2.12）：手机横屏时标题栏收矮（56 → 44），标题和「模型 · 强度」并成一行，
  /// 把高度让给消息区。只有横屏才这样；竖屏、平板（≥ 900dp，走平板布局）、桌面都不变。
  static const double landscapeAppBarHeight = 44;

  /// 当前是否手机横屏（[HomeMobileScaffold] 只在 < 900dp 的移动布局里用）。
  static bool isCompactLandscape(BuildContext context) =>
      MediaQuery.orientationOf(context) == Orientation.landscape;

  /// 当前移动布局标题栏的实际高度（不含状态栏）：横屏 44，其余 kToolbarHeight。
  /// 消息区顶部留白 / 查找栏等都用它，和标题栏保持一致。
  static double appBarHeight(BuildContext context) =>
      isCompactLandscape(context) ? landscapeAppBarHeight : kToolbarHeight;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    return InteractiveDrawer(
      controller: drawerController,
      side: DrawerSide.left,
      drawerWidth: MediaQuery.sizeOf(context).width * 0.75,
      scrimColor: cs.onSurface,
      maxScrimOpacity: 0.12,
      barrierDismissible: true,
      drawer: SideDrawer(
        userName: context.watch<UserProvider>().name,
        assistantName: _getAssistantName(context),
        closePickerTicker: assistantPickerCloseTick,
        loadingConversationIds: loadingConversationIds,
        globalSearchMode: globalSearchMode,
        globalSearchQuery: globalSearchQuery,
        onGlobalSearchQueryChanged: onGlobalSearchQueryChanged,
        onEnterGlobalSearch: onEnterGlobalSearch,
        onExitGlobalSearch: onExitGlobalSearch,
        onOpenGlobalSearchResult:
            (conversationId, messageId, surfaceKey) async {
              await onOpenGlobalSearchResult(
                conversationId,
                messageId,
                surfaceKey,
              );
              drawerController.close();
            },
        onSelectConversation: (id, {closeDrawer = true}) {
          onSelectConversation(id);
          if (closeDrawer) drawerController.close();
        },
        onNewConversation: ({closeDrawer = true}) async {
          await onCreateNewConversation();
          if (closeDrawer) drawerController.close();
        },
      ),
      child: ChatFrostedBackdrop(
        backdrop: const MobileBackgroundLayer(),
        child: Scaffold(
          key: scaffoldKey,
          resizeToAvoidBottomInset: true,
          extendBodyBehindAppBar: true,
          backgroundColor: Colors.transparent,
          appBar: appBarOverride ?? _buildAppBar(context, cs),
          body: body,
        ),
      ),
    );
  }

  String _getAssistantName(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final a = context.watch<AssistantProvider>().currentAssistant;
    final n = a?.name.trim();
    return (n == null || n.isEmpty) ? l10n.homePageDefaultAssistant : n;
  }

  PreferredSizeWidget _buildAppBar(BuildContext context, ColorScheme cs) {
    final isDesktopPlatform =
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux;
    // AI Pilot（0.2.12）：横屏紧凑标题栏——矮 12dp，标题 + 模型/强度并成一行，头像 28 → 24。
    final compact = isCompactLandscape(context);
    final useNewAssistantAvatarUx = context
        .watch<SettingsProvider>()
        .useNewAssistantAvatarUx;
    final hasModel = providerName != null && modelDisplay != null;
    final modelLabel = hasModel
        ? AipTitleModelLabel(
            modelDisplay: modelDisplay!,
            providerName: providerName!,
            modelStrengthLabel: modelStrengthLabel,
            onTap: onSelectModel,
            color: cs.onSurface.withValues(alpha: 0.6),
            fontSize: compact ? 12 : 11,
            alignment: compact ? Alignment.centerLeft : Alignment.topLeft,
          )
        : null;
    final conversationTitle = ConversationTitleBuilder(
      conversationId: conversationId,
      isTemporary: temporaryConversationEnabled,
      builder: (context, title) => AnimatedTextSwap(
        text: title,
        // 横屏并成一行：标题过长时省略，不换行
        maxLines: compact ? 1 : null,
        overflow: compact ? TextOverflow.ellipsis : null,
        style: TextStyle(
          fontSize: isDesktopPlatform ? 14 : (compact ? 15 : 16),
          fontWeight: AppFontWeights.medium,
        ),
      ),
    );

    // 竖屏：标题一行 + 下面一行“模型名 · 强度 ▾”。
    // 横屏：标题和“模型名 · 强度 ▾”并成同一行，省掉第二行。
    final Widget portraitTitle = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        conversationTitle,
        if (modelLabel != null)
          // 0.2.14：标签文字贴顶（多出来的命中区留在下面），和标题的间距收紧。
          modelLabel,
      ],
    );
    final Widget compactTitle = Row(
      key: const ValueKey('aip-title-merged'),
      children: [
        Flexible(child: conversationTitle),
        if (modelLabel != null) ...[
          const SizedBox(width: 8),
          Flexible(child: modelLabel),
        ],
      ],
    );

    return AppBar(
      key: const ValueKey('aip-mobile-app-bar'),
      toolbarHeight: compact ? landscapeAppBarHeight : kToolbarHeight,
      systemOverlayStyle: (Theme.of(context).brightness == Brightness.dark)
          ? const SystemUiOverlayStyle(
              statusBarColor: Colors.transparent,
              statusBarIconBrightness: Brightness.light,
              statusBarBrightness: Brightness.dark,
            )
          : const SystemUiOverlayStyle(
              statusBarColor: Colors.transparent,
              statusBarIconBrightness: Brightness.dark,
              statusBarBrightness: Brightness.light,
            ),
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      leading: Builder(
        builder: (context) {
          return IosIconButton(
            size: 20,
            padding: EdgeInsets.all(compact ? 6 : 8),
            minSize: compact ? 36 : 40,
            builder: (color) => SvgPicture.asset(
              'assets/icons/list.svg',
              width: 14,
              height: 14,
              colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
            ),
            onTap: () {
              onDismissKeyboard();
              onToggleDrawer();
            },
          );
        },
      ),
      titleSpacing: compact ? 0 : 2,
      title: useNewAssistantAvatarUx
          ? Row(
              children: [
                _buildAssistantTitleAvatar(context, compact: compact),
                SizedBox(width: compact ? 8 : 10),
                Expanded(child: compact ? compactTitle : portraitTitle),
              ],
            )
          : (compact ? compactTitle : portraitTitle),
      actions: [
        IosIconButton(
          size: 20,
          minSize: compact ? 40 : 44,
          onTap: onOpenMiniMap,
          semanticLabel: AppLocalizations.of(context)!.miniMapTooltip,
          icon: Lucide.Map,
        ),
        IosIconButton(
          size: 22,
          minSize: compact ? 40 : 44,
          onTap: () async {
            if (canToggleTemporaryConversation) {
              await onToggleTemporaryConversation();
            } else {
              await onCreateNewConversation();
            }
          },
          semanticLabel: canToggleTemporaryConversation
              ? AppLocalizations.of(context)!.temporaryChatToggleTooltip
              : AppLocalizations.of(context)!.titleForLocale,
          icon: canToggleTemporaryConversation && !temporaryConversationEnabled
              ? Lucide.MessageCircleDashed
              : Lucide.MessageCirclePlus,
          builder:
              canToggleTemporaryConversation && temporaryConversationEnabled
              ? (color) => SvgPicture.asset(
                  'assets/icons/temporary_chat_checked.svg',
                  width: 22,
                  height: 22,
                  colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
                )
              : null,
        ),

        SizedBox(width: compact ? 0 : 4),
      ],
    );
  }

  Widget _buildAssistantTitleAvatar(BuildContext context, {bool compact = false}) {
    final assistantProvider = context.watch<AssistantProvider>();
    final currentAssistant = assistantProvider.currentAssistant;
    final currentAssistantId = assistantProvider.currentAssistantId;

    return IosCardPress(
      borderRadius: BorderRadius.circular(999),
      baseColor: Colors.transparent,
      padding: const EdgeInsets.all(2),
      longPressTimeout: const Duration(milliseconds: 280),
      onTap: () {
        onDismissKeyboard();
        onToggleDrawer();
      },
      onLongPress: currentAssistantId == null
          ? null
          : () {
              Haptics.light();
              AssistantEntryActions.openAssistantSettings(
                context,
                currentAssistantId,
              );
            },
      child: AssistantAvatar(
        assistant: currentAssistant,
        fallbackName: _getAssistantName(context),
        size: compact ? 24 : 28,
      ),
    );
  }
}

/// Mobile background widget with assistant-specific image and gradient overlay
class MobileBackgroundLayer extends StatelessWidget {
  const MobileBackgroundLayer({super.key});

  @override
  Widget build(BuildContext context) {
    return const ChatAssistantBackground();
  }
}

/// Scroll navigation buttons (scroll to bottom + scroll to previous message)
class ScrollNavigationButtons extends StatelessWidget {
  const ScrollNavigationButtons({
    super.key,
    required this.showJumpToBottom,
    required this.inputBarHeight,
    required this.hasMessages,
    required this.onScrollToBottom,
    required this.onScrollToPreviousQuestion,
  });

  final bool showJumpToBottom;
  final double inputBarHeight;
  final bool hasMessages;
  final VoidCallback onScrollToBottom;
  final VoidCallback onScrollToPreviousQuestion;

  @override
  Widget build(BuildContext context) {
    final showSetting = context.watch<SettingsProvider>().showMessageNavButtons;
    if (!showSetting || !hasMessages) return const SizedBox.shrink();

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bottomOffset = inputBarHeight + 12;

    return Stack(
      children: [
        // Scroll to bottom button
        Align(
          alignment: Alignment.bottomRight,
          child: SafeArea(
            top: false,
            bottom: false,
            child: IgnorePointer(
              ignoring: !showJumpToBottom,
              child: AnimatedScale(
                scale: showJumpToBottom ? 1.0 : 0.9,
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  opacity: showJumpToBottom ? 1 : 0,
                  child: Padding(
                    padding: EdgeInsets.only(right: 16, bottom: bottomOffset),
                    child: _ScrollButton(
                      isDark: isDark,
                      icon: Lucide.ChevronDown,
                      onTap: onScrollToBottom,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        // Scroll to previous message button
        Align(
          alignment: Alignment.bottomRight,
          child: SafeArea(
            top: false,
            bottom: false,
            child: IgnorePointer(
              ignoring: !showJumpToBottom,
              child: AnimatedScale(
                scale: showJumpToBottom ? 1.0 : 0.9,
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  opacity: showJumpToBottom ? 1 : 0,
                  child: Padding(
                    padding: EdgeInsets.only(
                      right: 16,
                      bottom: bottomOffset + 52,
                    ),
                    child: _ScrollButton(
                      isDark: isDark,
                      icon: Lucide.ChevronUp,
                      onTap: onScrollToPreviousQuestion,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ScrollButton extends StatelessWidget {
  const _ScrollButton({
    required this.isDark,
    required this.icon,
    required this.onTap,
  });

  final bool isDark;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ClipOval(
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: Container(
          decoration: BoxDecoration(
            color: isDark
                ? cs.onSurface.withValues(alpha: 0.06)
                : cs.surface.withValues(alpha: 0.07),
            shape: BoxShape.circle,
            border: Border.all(
              color: isDark
                  ? cs.onSurface.withValues(alpha: 0.10)
                  : cs.outline.withValues(alpha: 0.20),
              width: 1,
            ),
          ),
          child: Material(
            type: MaterialType.transparency,
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(
                  icon,
                  size: 16,
                  color: cs.onSurface.withValues(alpha: isDark ? 1.0 : 0.87),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Selection mode toolbar overlay
class SelectionToolbarOverlay extends StatelessWidget {
  const SelectionToolbarOverlay({
    super.key,
    required this.visible,
    required this.onCancel,
    required this.onConfirm,
  });

  final bool visible;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;

    return Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 122),
          child: AnimatedSlide(
            offset: visible ? Offset.zero : const Offset(0, 1),
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            child: AnimatedOpacity(
              opacity: visible ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOut,
              child: IgnorePointer(
                ignoring: !visible,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _GlassCircleButton(
                      icon: Lucide.X,
                      color: cs.onSurface,
                      onTap: onCancel,
                      semanticLabel: l10n.homePageCancel,
                    ),
                    const SizedBox(width: 14),
                    _GlassCircleButton(
                      icon: Lucide.Check,
                      color: cs.primary,
                      onTap: onConfirm,
                      semanticLabel: l10n.homePageDone,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GlassCircleButton extends StatefulWidget {
  const _GlassCircleButton({
    required this.icon,
    required this.color,
    required this.onTap,
    this.semanticLabel,
  });

  final IconData icon;
  final Color color;
  final VoidCallback onTap;
  final String? semanticLabel;

  @override
  State<_GlassCircleButton> createState() => _GlassCircleButtonState();
}

class _GlassCircleButtonState extends State<_GlassCircleButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final glassBase = cs.surface.withValues(alpha: 0.06);
    final overlay = cs.onSurface.withValues(alpha: isDark ? 0.06 : 0.05);
    final tileColor = _pressed
        ? Color.alphaBlend(overlay, glassBase)
        : glassBase;
    final borderColor = cs.outlineVariant.withValues(alpha: 0.10);

    return Semantics(
      button: true,
      label: widget.semanticLabel,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _pressed ? 0.95 : 1.0,
          duration: const Duration(milliseconds: 110),
          curve: Curves.easeOutCubic,
          child: ClipOval(
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
              child: Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: tileColor,
                  shape: BoxShape.circle,
                  border: Border.all(color: borderColor, width: 1.0),
                ),
                child: Center(
                  child: Icon(widget.icon, size: 18, color: widget.color),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}


/// AI Pilot（0.2.10）：标题栏第二行——“模型名 · 思考强度 ▾”（如 Claude Opus 5.5 · 高 ▾），
/// 点一下打开模型 + 思考强度面板（见 home_page.dart 的 onSelectModel）。
/// modelStrengthLabel 为空时沿用原来的“模型名 (服务商)”。
/// 0.2.14：不用 InkWell（点一下会浮出方形变色高亮，很粗糙）；改成无水波纹的
/// GestureDetector + 按下时的圆角胶囊淡色反馈。
class AipTitleModelLabel extends StatefulWidget {
  const AipTitleModelLabel({
    super.key,
    required this.modelDisplay,
    required this.providerName,
    this.modelStrengthLabel,
    required this.onTap,
    required this.color,
    this.fontSize = 11,
    this.alignment = Alignment.centerLeft,
  });

  final String modelDisplay;
  final String providerName;
  final String? modelStrengthLabel;
  final VoidCallback onTap;
  final Color color;

  /// 竖屏第二行是 11；横屏并进标题那一行时用 12（0.2.12）。
  final double fontSize;

  /// 文字在命中区里的位置：竖屏贴顶（收紧和标题的间距，多出来的命中区留在下面），
  /// 横屏垂直居中。
  final Alignment alignment;

  @override
  State<AipTitleModelLabel> createState() => _AipTitleModelLabelState();
}

class _AipTitleModelLabelState extends State<AipTitleModelLabel> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed == value || !mounted) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.modelStrengthLabel;
    // 0.2.14：整行都是命中区。原来 InkWell 只包着 11sp 的文字（约 14dp 高、宽也只到文字末尾），
    // 手指点在文字上下的空白或右侧经常点不开。现在最小 32 高（放进 56 / 44 的标题栏不会挤），
    // Align(heightFactor: 1) 把宽度铺满标题栏里这一行剩下的位置。
    // 按下反馈是贴字的圆角胶囊（BorderRadius 999），没有方形水波纹 / 高亮块。
    // 按下用 Listener 直接跟指针事件，和页面里其他手势竞争时也能立刻显示胶囊反馈
    // （GestureDetector 的 onTapDown 在竞争手势决出前要等 100ms）。
    return Semantics(
      button: true,
      child: Listener(
        onPointerDown: (_) => _setPressed(true),
        onPointerUp: (_) => _setPressed(false),
        onPointerCancel: (_) => _setPressed(false),
        child: GestureDetector(
          key: const ValueKey('aip-title-model'),
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 32, minWidth: 44),
            child: Align(
              alignment: widget.alignment,
              heightFactor: 1,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 110),
                curve: Curves.easeOut,
                decoration: BoxDecoration(
                  color: _pressed
                      ? widget.color.withValues(alpha: 0.12)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: AnimatedTextSwap(
                  text: label != null
                      ? '$label ▾'
                      : '${widget.modelDisplay} (${widget.providerName})',
                  style: TextStyle(
                    fontSize: widget.fontSize,
                    color: widget.color,
                    fontWeight: AppFontWeights.medium,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
