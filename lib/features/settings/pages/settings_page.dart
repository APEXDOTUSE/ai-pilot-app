// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-20. See MODIFICATIONS.md.
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../../../aip/aip_config.dart';
import '../../../aip/aip_provider_sync.dart';
import '../../../aip/aip_session.dart';
import '../../../aip/aip_update.dart';
import '../../../aip/pages/aip_about_page.dart';
import '../../../aip/pages/aip_account_card.dart';
import '../../../aip/pages/aip_group_section.dart';
import '../../../aip/pages/aip_update_ui.dart';
import '../../../aip/pages/aip_voice_section.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../l10n/app_localizations.dart';
import 'package:provider/provider.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../core/providers/settings_provider.dart';
import '../../model/pages/default_model_page.dart';
import 'display_settings_page.dart';
import '../../assistant/pages/assistant_settings_page.dart';
import 'log_viewer_page.dart';
import '../../quick_phrase/pages/quick_phrases_page.dart';
import '../../../shared/widgets/section_card.dart';
import 'storage_space_page.dart';
import '../../stats/pages/stats_page.dart';
import '../../../core/services/storage/storage_usage_service.dart';
import '../../../core/services/haptics.dart';
import 'package:Kelivo/theme/app_font_weights.dart';
import 'package:Kelivo/theme/app_semantic_colors.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final settings = context.watch<SettingsProvider>();

    String modeLabel(ThemeMode m) {
      final l10n = AppLocalizations.of(context)!;
      switch (m) {
        case ThemeMode.dark:
          return l10n.settingsPageDarkMode;
        case ThemeMode.light:
          return l10n.settingsPageLightMode;
        case ThemeMode.system:
          return l10n.settingsPageSystemMode;
      }
    }

    Future<void> pickThemeMode() async {
      final settingsProvider = context.read<SettingsProvider>();
      final selected = await showModalBottomSheet<ThemeMode>(
        context: context,
        backgroundColor: context.overlaySurface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        builder: (ctx) {
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _sheetOption(
                    ctx,
                    icon: Lucide.Monitor,
                    label: modeLabel(ThemeMode.system),
                    onTap: () => Navigator.of(ctx).pop(ThemeMode.system),
                  ),
                  _sheetDivider(ctx),
                  _sheetOption(
                    ctx,
                    icon: Lucide.Sun,
                    label: modeLabel(ThemeMode.light),
                    onTap: () => Navigator.of(ctx).pop(ThemeMode.light),
                  ),
                  _sheetDivider(ctx),
                  _sheetOption(
                    ctx,
                    icon: Lucide.Moon,
                    label: modeLabel(ThemeMode.dark),
                    onTap: () => Navigator.of(ctx).pop(ThemeMode.dark),
                  ),
                ],
              ),
            ),
          );
        },
      );
      if (selected != null) {
        await settingsProvider.setThemeMode(selected);
      }
    }

    // iOS-style section header (neutral color, not theme color)
    Widget header(String text, {bool first = false}) => Padding(
      padding: EdgeInsets.fromLTRB(12, first ? 2 : 12, 12, 6),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          fontWeight: AppFontWeights.semibold,
          color: cs.onSurface.withValues(alpha: 0.8),
        ),
      ),
    );

    return Scaffold(
      appBar: AppBar(
        leading: Tooltip(
          message: l10n.settingsPageBackButton,
          child: _TactileIconButton(
            icon: Lucide.ArrowLeft,
            color: cs.onSurface,
            size: 22,
            onTap: () => Navigator.of(context).maybePop(),
          ),
        ),
        title: Text(l10n.settingsPageTitle),
      ),
      // AI Pilot：这一版只保留聊天要用到的设置；工作区、MCP、搜索、语音、
      // 备份、代理、多服务商等入口收起（见 AipFeatures），设置搜索也一并收起，
      // 免得从搜索结果进到这些页面。
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        children: [
          header('账号', first: true),
          const AipAccountCard(),

          // AI Pilot：自己切换分组（Claude、GPT 各自选）；用 API 密钥登录时没有
          ListenableBuilder(
            listenable: AipSession.instance,
            builder: (context, _) {
              if (AipSession.instance.keyMode) return const SizedBox.shrink();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  header('分组'),
                  const AipGroupSection(),
                ],
              );
            },
          ),

          const SizedBox(height: 12),
          header(l10n.settingsPageGeneralSection),
          SectionCard(
            children: [
              _iosNavRow(
                context,
                icon: Lucide.SunMoon,
                label: l10n.settingsPageColorMode,
                detailText: modeLabel(settings.themeMode),
                onTap: pickThemeMode,
              ),
              _iosDivider(context),
              _iosNavRow(
                context,
                icon: Lucide.Monitor,
                label: l10n.settingsPageDisplay,
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const DisplaySettingsPage(),
                    ),
                  );
                },
              ),
              _iosDivider(context),
              _iosNavRow(
                context,
                icon: Lucide.Bot,
                label: l10n.settingsPageAssistant,
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const AssistantSettingsPage(),
                    ),
                  );
                },
              ),
              _iosDivider(context),
              _iosNavRow(
                context,
                icon: Lucide.Zap,
                label: l10n.settingsPageQuickPhrase,
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const QuickPhrasesPage()),
                  );
                },
              ),
            ],
          ),

          // AI Pilot：语音输入（连着蓝牙耳机时用耳机麦克风）
          if (AipFeatures.voiceInput) ...[
            const SizedBox(height: 12),
            header('语音输入'),
            const AipVoiceSection(),
          ],

          const SizedBox(height: 12),
          header('模型'),
          SectionCard(
            children: [
              _iosNavRow(
                context,
                icon: Lucide.Heart,
                label: l10n.settingsPageDefaultModel,
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const DefaultModelPage()),
                  );
                },
              ),
              _iosDivider(context),
              const _AipRefreshModelsRow(),
              if (settings
                  .getProviderConfig(AipConfig.gptProviderKey)
                  .enabled) ...[
                _iosDivider(context),
                _iosNavRow(
                  context,
                  icon: LucideIcons.arrowLeftRight,
                  label: 'GPT 接口格式',
                  detailText: settings.aipGptUseResponses
                      ? 'Responses'
                      : 'Chat Completions',
                  onTap: () => _pickGptApi(context),
                ),
              ],
            ],
          ),

          const SizedBox(height: 12),
          header(l10n.settingsPageDataSection),
          SectionCard(
            children: [
              _iosNavRow(
                context,
                icon: Lucide.HardDrive,
                label: l10n.settingsPageChatStorage,
                detailBuilder: (_) => const _ChatStorageSummary(),
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const StorageSpacePage()),
                  );
                },
              ),
              _iosDivider(context),
              _iosNavRow(
                context,
                icon: Lucide.ChartColumnBig,
                label: l10n.settingsPageStatistics,
                onTap: () {
                  Navigator.of(
                    context,
                  ).push(MaterialPageRoute(builder: (_) => const StatsPage()));
                },
              ),
            ],
          ),

          const SizedBox(height: 12),
          header(l10n.settingsPageAboutSection),
          SectionCard(
            children: [
              _iosNavRow(
                context,
                icon: Lucide.BadgeInfo,
                label: l10n.settingsPageAbout,
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const AipAboutPage()),
                  );
                },
              ),
              // AI Pilot：检查更新（下载和安装见 lib/aip/aip_update.dart）
              if (AipUpdater.instance != null) ...[
                _iosDivider(context),
                _iosNavRow(
                  context,
                  icon: LucideIcons.refreshCw,
                  label: '检查更新',
                  detailBuilder: (_) => const AipUpdateBadge(),
                  onTap: () => aipCheckForUpdate(context),
                ),
              ],
              if (settings.requestLogEnabled ||
                  settings.flutterLogEnabled ||
                  settings.contextLogEnabled) ...[
                _iosDivider(context),
                _iosNavRow(
                  context,
                  icon: Lucide.FileText,
                  label: l10n.settingsPageLogs,
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const LogViewerPage()),
                    );
                  },
                ),
              ],
            ],
          ),

          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

/// GPT 走 OpenAI 兼容格式，有两种接口。默认 Chat Completions；
/// 某个模型在这种接口下报错时可以换成 Responses 再试。
Future<void> _pickGptApi(BuildContext context) async {
  final settings = context.read<SettingsProvider>();
  final picked = await showModalBottomSheet<bool>(
    context: context,
    backgroundColor: context.overlaySurface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(
                'GPT 模型使用的接口格式。一般不用改；如果 GPT 模型发消息报错，可以换另一种再试。',
                style: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: Theme.of(
                    ctx,
                  ).colorScheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
            ),
            _sheetOption(
              ctx,
              icon: settings.aipGptUseResponses
                  ? LucideIcons.circle
                  : LucideIcons.circleCheck,
              label: 'Chat Completions（默认）',
              onTap: () => Navigator.of(ctx).pop(false),
            ),
            _sheetDivider(ctx),
            _sheetOption(
              ctx,
              icon: settings.aipGptUseResponses
                  ? LucideIcons.circleCheck
                  : LucideIcons.circle,
              label: 'Responses',
              onTap: () => Navigator.of(ctx).pop(true),
            ),
          ],
        ),
      ),
    ),
  );
  if (picked != null) await settings.setAipGptUseResponses(picked);
}

/// “刷新模型列表”：重新核对密钥并从网关取模型清单。
class _AipRefreshModelsRow extends StatefulWidget {
  const _AipRefreshModelsRow();

  @override
  State<_AipRefreshModelsRow> createState() => _AipRefreshModelsRowState();
}

class _AipRefreshModelsRowState extends State<_AipRefreshModelsRow> {
  bool _busy = false;

  Future<void> _refresh() async {
    if (_busy) return;
    final settings = context.read<SettingsProvider>();
    setState(() => _busy = true);
    await AipProviderSync.refresh(settings);
    if (!mounted) return;
    setState(() => _busy = false);
    showAppSnackBar(
      context,
      message: '模型列表已刷新，共 ${_count(settings)} 个模型',
      type: NotificationType.success,
    );
  }

  int _count(SettingsProvider settings) => [
    for (final key in AipConfig.providerKeys)
      if (settings.getProviderConfig(key).enabled)
        settings.getProviderConfig(key).models.length,
  ].fold(0, (a, b) => a + b);

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    return _iosNavRow(
      context,
      icon: Lucide.RefreshCw,
      label: '刷新模型列表',
      detailText: _busy ? '正在刷新…' : '${_count(settings)} 个模型',
      onTap: _refresh,
    );
  }
}

// --- iOS-style widgets for Settings page ---

Widget _iosDivider(BuildContext context) {
  final cs = Theme.of(context).colorScheme;
  // Restore previous visual: align with icon slot (36) + gap (12) + padding (12)
  return Divider(
    height: 6,
    thickness: 0.6,
    indent: 54,
    endIndent: 12,
    color: cs.outlineVariant.withValues(alpha: 0.18),
  );
}

// Shared color tween wrapper to mimic iOS gentle press color transition
class _AnimatedPressColor extends StatelessWidget {
  const _AnimatedPressColor({
    required this.pressed,
    required this.base,
    required this.builder,
  });
  final bool pressed;
  final Color base;
  final Widget Function(Color color) builder;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final target = pressed
        ? (Color.lerp(base, cs.surface, 0.55) ?? base)
        : base;
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: target),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      builder: (context, color, _) => builder(color ?? base),
    );
  }
}

class _ChatStorageSummary extends StatefulWidget {
  const _ChatStorageSummary();

  @override
  State<_ChatStorageSummary> createState() => _ChatStorageSummaryState();
}

class _ChatStorageSummaryState extends State<_ChatStorageSummary> {
  late Future<StorageUsageReport> _future;

  @override
  void initState() {
    super.initState();
    _future = StorageUsageService.computeReport();
  }

  String _fmtBytes(int bytes) {
    const kb = 1024;
    const mb = kb * 1024;
    const gb = mb * 1024;
    if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(2)} GB';
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(2)} MB';
    if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final style = TextStyle(
      color: cs.onSurface.withValues(alpha: 0.6),
      fontSize: 13,
    );

    return FutureBuilder<StorageUsageReport>(
      future: _future,
      builder: (context, snapshot) {
        final data = snapshot.data;
        if (snapshot.connectionState != ConnectionState.done) {
          return Text(l10n.settingsPageCalculating, style: style);
        }
        return Text(_fmtBytes(data?.totalBytes ?? 0), style: style);
      },
    );
  }
}

Widget _iosNavRow(
  BuildContext context, {
  required IconData icon,
  required String label,
  VoidCallback? onTap,
  String? detailText,
  Widget Function(BuildContext ctx)? detailBuilder,
}) {
  final cs = Theme.of(context).colorScheme;
  final interactive = onTap != null;
  return _TactileRow(
    onTap: onTap,
    pressedScale: 1.00,
    haptics: false,
    builder: (pressed) {
      final baseColor = cs.onSurface.withValues(alpha: 0.9);
      return _AnimatedPressColor(
        pressed: pressed,
        base: baseColor,
        builder: (c) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            child: Row(
              children: [
                SizedBox(width: 36, child: Icon(icon, size: 20, color: c)),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 15,
                      color: c,
                      fontWeight: AppFontWeights.medium,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (detailBuilder != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: DefaultTextStyle.merge(
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurface.withValues(alpha: 0.6),
                      ),
                      child: detailBuilder(context),
                    ),
                  )
                else if (detailText != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Text(
                      detailText,
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                  ),
                if (interactive) Icon(Lucide.ChevronRight, size: 16, color: c),
              ],
            ),
          );
        },
      );
    },
  );
}

class _TactileRow extends StatefulWidget {
  const _TactileRow({
    required this.builder,
    this.onTap,
    this.pressedScale = 1.00,
    this.haptics = true,
  });
  final Widget Function(bool pressed) builder;
  final VoidCallback? onTap;
  final double pressedScale;
  final bool haptics;
  @override
  State<_TactileRow> createState() => _TactileRowState();
}

class _TactileRowState extends State<_TactileRow> {
  bool _pressed = false;
  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: widget.onTap == null ? null : (_) => _setPressed(true),
      onTapUp: widget.onTap == null ? null : (_) => _setPressed(false),
      onTapCancel: widget.onTap == null ? null : () => _setPressed(false),
      onTap: widget.onTap == null
          ? null
          : () {
              if (widget.haptics &&
                  context.read<SettingsProvider>().hapticsOnListItemTap) {
                Haptics.soft();
              }
              widget.onTap!.call();
            },
      child: widget.builder(_pressed),
    );
  }
}

// Icon-only tactile button for AppBar: no ripple, slight press scale
class _TactileIconButton extends StatefulWidget {
  const _TactileIconButton({
    required this.icon,
    required this.color,
    required this.onTap,
    this.size = 22,
  });

  final IconData icon;
  final Color color;
  final VoidCallback onTap;
  final double size;

  @override
  State<_TactileIconButton> createState() => _TactileIconButtonState();
}

class _TactileIconButtonState extends State<_TactileIconButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final base = widget.color;
    final pressColor = base.withValues(alpha: 0.7);
    final icon = Icon(
      widget.icon,
      size: widget.size,
      color: _pressed ? pressColor : base,
    );

    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: () {
          Haptics.light();
          widget.onTap();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: icon,
        ),
      ),
    );
  }
}

// Bottom sheet iOS-style option with tactile feedback (no ripple)
Widget _sheetOption(
  BuildContext context, {
  required IconData icon,
  required String label,
  required VoidCallback onTap,
}) {
  final cs = Theme.of(context).colorScheme;
  final isDark = Theme.of(context).brightness == Brightness.dark;
  return _TactileRow(
    pressedScale: 1.00,
    haptics: true,
    onTap: onTap,
    builder: (pressed) {
      final base = cs.onSurface;
      final bgTarget = pressed
          ? (cs.onSurface.withValues(alpha: isDark ? 0.06 : 0.05))
          : Colors.transparent;
      return _AnimatedPressColor(
        pressed: pressed,
        base: base,
        builder: (c) {
          return AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            color: bgTarget,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                SizedBox(width: 24, child: Icon(icon, size: 20, color: c)),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(label, style: TextStyle(fontSize: 15, color: c)),
                ),
              ],
            ),
          );
        },
      );
    },
  );
}

Widget _sheetDivider(BuildContext context) {
  final cs = Theme.of(context).colorScheme;
  return Divider(
    height: 1,
    thickness: 0.6,
    indent: 52,
    endIndent: 16,
    color: cs.outlineVariant.withValues(alpha: 0.18),
  );
}
