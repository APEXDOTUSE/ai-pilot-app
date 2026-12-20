// 设置页“分组”一块：显示 Claude、GPT 各自当前的分组，可以切换（照电脑版）。
// 切换时把这台手机的专用密钥移到新分组，密钥本身不变；选完保存，后续请求立即用新分组。
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../shared/widgets/section_card.dart';
import '../../shared/widgets/snackbar.dart';
import '../aip_session.dart';
import '../gateway_api.dart';

class AipGroupSection extends StatefulWidget {
  const AipGroupSection({super.key});

  @override
  State<AipGroupSection> createState() => _AipGroupSectionState();
}

class _AipGroupSectionState extends State<AipGroupSection> {
  Map<AipApp, AipGroupView>? _views;
  bool _loading = true;
  bool _failed = false;
  AipApp? _busy;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final v = await AipSession.instance.loadGroups();
      if (!mounted) return;
      setState(() {
        _views = v;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  Future<void> _pick(AipApp app, AipGroupView view) async {
    if (_busy != null || view.options.isEmpty) return;
    final cs = Theme.of(context).colorScheme;
    final chosen = await showModalBottomSheet<GatewayGroup>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        // 快速双击同一项时只关一次清单（第二次不能再把设置页也关了）
        var popped = false;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Text(
                  '选择 ${app.label} 分组',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              for (final g in view.options)
                ListTile(
                  title: Text(g.name, style: const TextStyle(fontSize: 15)),
                  trailing: g.id == view.currentId
                      ? Icon(LucideIcons.check, size: 18, color: cs.primary)
                      : null,
                  onTap: () {
                    if (popped) return;
                    popped = true;
                    Navigator.of(ctx).pop(g);
                  },
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
    if (chosen == null || chosen.id == view.currentId) return;
    setState(() => _busy = app);
    try {
      await AipSession.instance.setGroup(app, chosen);
      if (!mounted) return;
      // 先把界面上的当前分组改成新选的：后面重新取分组就算失败，也不会显示回旧分组
      final cur = _views;
      if (cur != null && cur[app] != null) {
        setState(() {
          _views = {
            ...cur,
            app: AipGroupView(
              options: cur[app]!.options,
              currentId: chosen.id,
            ),
          };
        });
      }
      showAppSnackBar(
        context,
        message: '已切换到 ${chosen.name}',
        type: NotificationType.success,
      );
      await _load();
    } on ApiError catch (e) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        message: e.message,
        type: NotificationType.error,
      );
    } catch (_) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        message: '切换失败，请稍后重试。',
        type: NotificationType.error,
      );
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurface.withValues(alpha: 0.6);
    final session = AipSession.instance;
    if (session.keyMode) return const SizedBox.shrink();

    final views = _views;
    final apps = [
      for (final app in AipApp.values)
        if (views != null && views[app] != null) app,
    ];

    Widget row(AipApp app, AipGroupView view) {
      final busy = _busy == app;
      // 当前分组不可用（null）时，就算只剩一个可选分组也得能点，好让用户选回来
      final canSwitch =
          view.options.isNotEmpty &&
          _busy == null &&
          (view.options.length > 1 || view.currentId == null);
      final name = view.current?.name ?? '未选择（当前分组不可用）';
      return ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 14),
        title: Text(app.label, style: const TextStyle(fontSize: 15)),
        trailing: busy
            ? const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 180),
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: muted),
                    ),
                  ),
                  if (canSwitch) ...[
                    const SizedBox(width: 2),
                    Icon(LucideIcons.chevronRight, size: 16, color: muted),
                  ],
                ],
              ),
        onTap: canSwitch ? () => _pick(app, view) : null,
      );
    }

    Widget body;
    if (_loading && views == null) {
      body = ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 14),
        title: const Text('分组', style: TextStyle(fontSize: 15)),
        trailing: const SizedBox.square(
          dimension: 16,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    } else if (_failed && views == null) {
      body = ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 14),
        title: const Text('分组加载失败', style: TextStyle(fontSize: 15)),
        subtitle: Text(
          '点此重试',
          style: TextStyle(fontSize: 12, color: muted),
        ),
        onTap: _busy == null ? _load : null,
      );
    } else if (apps.isEmpty) {
      body = Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Text(
          '当前账号没有可切换的分组',
          style: TextStyle(fontSize: 13, color: muted),
        ),
      );
    } else {
      body = Column(
        children: [
          for (var i = 0; i < apps.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                indent: 14,
                endIndent: 14,
                color: cs.onSurface.withValues(alpha: 0.08),
              ),
            row(apps[i], views![apps[i]]!),
          ],
          if (_failed)
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              title: Text(
                '刷新失败，点此重试',
                style: TextStyle(fontSize: 12, color: muted),
              ),
              onTap: _busy == null ? _load : null,
            ),
        ],
      );
    }
    return SectionCard(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      child: Material(type: MaterialType.transparency, child: body),
    );
  }
}
