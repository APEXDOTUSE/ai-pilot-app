// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-24. See MODIFICATIONS.md.
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/theme/chat_bubble_style.dart';

import 'frosted/frosted_surface.dart';
import 'package:Kelivo/shared/markdown/markdown_surface_scope.dart';

({ChatMessageBackgroundStyle style, ChatBubbleStyleOverrides overrides})
_chatSurfaceStyleSelection(BuildContext context, ChatBubbleStyleTarget target) {
  try {
    return context.select<
      SettingsProvider,
      ({ChatMessageBackgroundStyle style, ChatBubbleStyleOverrides overrides})
    >(
      (s) => (
        style: s.chatMessageBackgroundStyle,
        overrides: s.chatBubbleStyleOverridesFor(target),
      ),
    );
  } on ProviderNotFoundException {
    return (
      style: ChatMessageBackgroundStyle.defaultStyle,
      overrides: const ChatBubbleStyleOverrides(),
    );
  }
}

/// 0.2.12：聊天里“自己发的消息”气泡最终显示的颜色（背景 + 文字），和聊天消息气泡（user）的
/// 配色是同一套：默认样式是主色淡底（浅色 8% / 深色 15%）叠在页面底色（surface）上，
/// 实心 / 磨砂样式用各自解析出来的背景（半透明时同样叠在 surface 上，结果不透明）。
/// 按住说话的识别气泡用它，和发送出去的气泡是同一个颜色；浮层盖在暗色遮罩上也不会变透。
({Color background, Color foreground}) chatSentBubbleColors(BuildContext context) {
  final theme = Theme.of(context);
  final cs = theme.colorScheme;
  final isDark = theme.brightness == Brightness.dark;
  final selection = _chatSurfaceStyleSelection(
    context,
    ChatBubbleStyleTarget.user,
  );
  if (selection.style == ChatMessageBackgroundStyle.defaultStyle) {
    final tint = isDark
        ? cs.primary.withValues(alpha: 0.15)
        : cs.primary.withValues(alpha: 0.08);
    return (
      background: Color.alphaBlend(tint, cs.surface),
      foreground: cs.onSurface,
    );
  }
  final resolved = resolveBubbleStyle(
    cs,
    theme.brightness,
    selection.style,
    selection.overrides,
  );
  final bg = resolved.background.a < 1
      ? Color.alphaBlend(resolved.background, cs.surface)
      : resolved.background;
  return (background: bg, foreground: resolved.text);
}

/// 0.2.12：按住说话的识别气泡——直接用聊天里“自己发的消息”气泡同一套渲染
/// （[buildSharedChatSurface]，target = user）：默认样式是主色淡底叠在页面底色上，实心 / 磨砂 /
/// 自定义背景 / 圆角 / 文字色全都跟用户的聊天气泡设置走。
/// 聊天气泡是叠在页面底色（[ColorScheme.surface]）上的；浮层底下是暗色遮罩，所以实心 / 磨砂
/// （半透明）先在下面垫一层页面底色再叠气泡的底色——合成结果和聊天里看到的一样，不会透出遮罩变暗。
Widget buildChatSentBubble(
  BuildContext context, {
  required Widget child,
  required BorderRadius borderRadius,
  required EdgeInsetsGeometry padding,
}) {
  final theme = Theme.of(context);
  final cs = theme.colorScheme;
  final selection = _chatSurfaceStyleSelection(
    context,
    ChatBubbleStyleTarget.user,
  );
  if (selection.style == ChatMessageBackgroundStyle.defaultStyle) {
    // 默认样式：chatSentBubbleColors 已经算出“主色淡底叠在页面底色上”的不透明结果
    // （浅色 ≈#ECEEF4，深色 ≈#2A2E3C）。
    return buildSharedChatSurface(
      context,
      target: ChatBubbleStyleTarget.user,
      borderRadius: borderRadius,
      padding: padding,
      defaultColor: chatSentBubbleColors(context).background,
      child: child,
    );
  }
  final resolved = resolveBubbleStyle(
    cs,
    theme.brightness,
    selection.style,
    selection.overrides,
  );
  return DecoratedBox(
    decoration: BoxDecoration(
      color: cs.surface,
      borderRadius: BorderRadius.circular(resolved.radius),
    ),
    child: buildSharedChatSurface(
      context,
      target: ChatBubbleStyleTarget.user,
      borderRadius: borderRadius,
      padding: padding,
      child: child,
    ),
  );
}

Color chatSurfacePlainTextColor(BuildContext context, {bool isUser = false}) {
  final theme = Theme.of(context);
  final cs = theme.colorScheme;
  final selection = _chatSurfaceStyleSelection(
    context,
    isUser ? ChatBubbleStyleTarget.user : ChatBubbleStyleTarget.assistant,
  );
  if (selection.style == ChatMessageBackgroundStyle.defaultStyle) {
    return cs.onSurface;
  }
  return resolveBubbleStyle(
    cs,
    theme.brightness,
    selection.style,
    selection.overrides,
  ).text;
}

/// 0.2.14：聊天里“自己发的消息”气泡正文的字体（字重 / 字号 / 行高 / 字距），和按住说话的
/// 识别气泡正文同一份（用户反馈“为什么语音输入的字体那么粗”：之前识别气泡写死了 20sp w600，
/// 而发送消息气泡是移动端 15.5sp、常规字重 w400）。字重 / 字距不另外写死，跟随主题
/// bodyMedium（Material 3 默认 w400）；颜色是气泡文字色（默认 onSurface，实心 / 磨砂 /
/// 自定义样式用各自解析出来的文字色）。
TextStyle chatSentBubbleTextStyle(BuildContext context) {
  final theme = Theme.of(context);
  final isDesktop =
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;
  final baseUser = isDesktop ? 14.0 : 15.5;
  return (theme.textTheme.bodyMedium ?? const TextStyle()).copyWith(
    fontSize: baseUser,
    height: 1.4,
    color: chatSurfacePlainTextColor(context, isUser: true),
  );
}

Widget buildSharedChatSurface(
  BuildContext context, {
  required Widget child,
  required BorderRadius borderRadius,
  required EdgeInsetsGeometry padding,
  Color? defaultColor,
  bool bare = false,
  ChatBubbleStyleTarget target = ChatBubbleStyleTarget.assistant,
}) {
  final theme = Theme.of(context);
  final cs = theme.colorScheme;
  final selection = _chatSurfaceStyleSelection(context, target);
  final style = selection.style;
  final overrides = selection.overrides;
  final resolved = resolveBubbleStyle(cs, theme.brightness, style, overrides);
  Widget content = bare ? child : Padding(padding: padding, child: child);
  if (style != ChatMessageBackgroundStyle.defaultStyle &&
      overrides.hasTextOverride(theme.brightness)) {
    content = DefaultTextStyle.merge(
      style: TextStyle(color: resolved.text),
      child: content,
    );
  }
  if (bare) return content;

  final customBackgroundArgb = theme.brightness == Brightness.dark
      ? overrides.backgroundArgbDark
      : overrides.backgroundArgbLight;
  // A lightly tinted bubble does not provide the .66 veil assumed by the
  // frosted block tokens. A translucent solid bubble needs the same treatment.
  final surfaceKind = resolved.background.a < .66
      ? MarkdownSurfaceKind.tinted
      : style == ChatMessageBackgroundStyle.solid && resolved.background.a == 1
      ? MarkdownSurfaceKind.solid
      : MarkdownSurfaceKind.frosted;
  switch (style) {
    case ChatMessageBackgroundStyle.frosted:
      final radius = BorderRadius.circular(resolved.radius);
      return FrostedSurface(
        style: resolved,
        borderRadius: radius,
        isUser: target == ChatBubbleStyleTarget.user,
        child: MarkdownSurfaceScope(
          kind: surfaceKind,
          backgroundColor: resolved.background,
          hasCustomBackground: customBackgroundArgb != null,
          child: content,
        ),
      );
    case ChatMessageBackgroundStyle.solid:
      final radius = BorderRadius.circular(resolved.radius);
      return DecoratedBox(
        decoration: BoxDecoration(
          color: resolved.background,
          borderRadius: radius,
          border: Border.all(
            color: resolved.border,
            width: resolved.borderWidth,
          ),
        ),
        child: MarkdownSurfaceScope(
          kind: surfaceKind,
          backgroundColor: resolved.background,
          hasCustomBackground: customBackgroundArgb != null,
          child: content,
        ),
      );
    case ChatMessageBackgroundStyle.defaultStyle:
      if (defaultColor == null) {
        return content;
      }
      return DecoratedBox(
        decoration: BoxDecoration(
          color: defaultColor,
          borderRadius: borderRadius,
        ),
        child: MarkdownSurfaceScope(
          kind: MarkdownSurfaceKind.tinted,
          backgroundColor: defaultColor,
          child: content,
        ),
      );
  }
}

/// Quiet fill used by compact cards and chips inside the chat timeline.
Color chatQuietFill(BuildContext context) {
  final theme = Theme.of(context);
  return theme.colorScheme.onSurface.withValues(
    alpha: theme.brightness == Brightness.dark ? 0.06 : 0.04,
  );
}

class ChatSurfaceForegroundPalette {
  const ChatSurfaceForegroundPalette({
    required this.strong,
    required this.medium,
    required this.muted,
    required this.body,
    required this.divider,
    required this.accent,
  });

  final Color strong;
  final Color medium;
  final Color muted;
  final Color body;
  final Color divider;
  final Color accent;

  @override
  bool operator ==(Object other) =>
      other is ChatSurfaceForegroundPalette &&
      other.strong == strong &&
      other.medium == medium &&
      other.muted == muted &&
      other.body == body &&
      other.divider == divider &&
      other.accent == accent;

  @override
  int get hashCode => Object.hash(strong, medium, muted, body, divider, accent);
}

class ChatSurfaceTheme extends InheritedWidget {
  const ChatSurfaceTheme({
    super.key,
    required this.palette,
    required super.child,
  });

  final ChatSurfaceForegroundPalette palette;

  static ChatSurfaceForegroundPalette? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<ChatSurfaceTheme>()
        ?.palette;
  }

  @override
  bool updateShouldNotify(ChatSurfaceTheme oldWidget) =>
      palette != oldWidget.palette;
}

ChatSurfaceForegroundPalette chatSurfaceForegroundPalette(
  BuildContext context, {
  bool isUser = false,
}) {
  if (!isUser) {
    final inherited = ChatSurfaceTheme.maybeOf(context);
    if (inherited != null) return inherited;
  }
  return computeChatSurfaceForegroundPalette(
    context,
    target: isUser
        ? ChatBubbleStyleTarget.user
        : ChatBubbleStyleTarget.assistant,
  );
}

ChatSurfaceForegroundPalette computeChatSurfaceForegroundPalette(
  BuildContext context, {
  ChatBubbleStyleTarget target = ChatBubbleStyleTarget.assistant,
}) {
  final theme = Theme.of(context);
  final cs = theme.colorScheme;
  final selection = _chatSurfaceStyleSelection(context, target);
  if (selection.style == ChatMessageBackgroundStyle.defaultStyle) {
    return ChatSurfaceForegroundPalette(
      strong: cs.secondary,
      medium: cs.secondary.withValues(alpha: 0.9),
      muted: cs.onSurface.withValues(alpha: 0.5),
      body: cs.onSurface.withValues(alpha: 0.7),
      divider: theme.brightness == Brightness.dark
          ? cs.onSurface.withValues(alpha: 0.24)
          : cs.outline.withValues(alpha: 0.15),
      accent: cs.primary,
    );
  }

  final base = resolveBubbleStyle(
    cs,
    theme.brightness,
    selection.style,
    selection.overrides,
  ).text;
  final bool isDark = theme.brightness == Brightness.dark;
  return ChatSurfaceForegroundPalette(
    strong: base.withValues(alpha: isDark ? 0.88 : 0.78),
    medium: base.withValues(alpha: isDark ? 0.76 : 0.66),
    muted: base.withValues(alpha: isDark ? 0.56 : 0.46),
    body: base.withValues(alpha: isDark ? 0.72 : 0.6),
    divider: base.withValues(alpha: isDark ? 0.16 : 0.14),
    accent: base.withValues(alpha: isDark ? 0.84 : 0.74),
  );
}
