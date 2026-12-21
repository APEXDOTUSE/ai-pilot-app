// 应用更新的界面：提示框（普通更新）、整屏页面（强制更新）、设置里的“检查更新”。
// 逻辑在 aip_update.dart；这里只负责显示和按钮。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../shared/widgets/snackbar.dart';
import '../aip_logo.dart';
import '../aip_update.dart';

/// 各品牌手机上“允许安装未知应用”的大致位置，以及安装时可能遇到的拦截。
/// 路径名称随系统版本变化，以“去设置”按钮跳到的页面为准，文字只是辅助。
({String path, String? extra}) aipInstallHint(String brand) {
  final b = brand.toLowerCase();
  bool any(List<String> names) => names.any(b.contains);
  if (any(['xiaomi', 'redmi', 'poco'])) {
    return (
      path: '设置 → 隐私保护 → 特殊权限设置 → 安装未知应用 → AI Pilot',
      extra: '安装时会出现“安全检测”倒计时，结束后点“继续安装”。开着“纯净模式”的，需要先关闭或按提示授权。',
    );
  }
  if (any(['huawei', 'honor'])) {
    return (
      path: '设置 → 安全 → 更多安全设置 → 安装外部来源应用 → AI Pilot',
      extra: '开着“纯净模式”时会被拦截：在提示里选“仍然安装”，或先关闭纯净模式。',
    );
  }
  if (any(['oppo', 'oneplus', 'realme'])) {
    return (
      path: '设置 → 权限与隐私 → 特殊应用权限 → 安装未知应用 → AI Pilot',
      extra: '部分系统版本在安装前会要求输入账号密码或做一次风险确认。',
    );
  }
  if (any(['vivo', 'iqoo'])) {
    return (
      path: '设置 → 安全 → 更多安全设置 → 安装未知应用 → AI Pilot',
      extra: '安装前可能要求验证账号密码。',
    );
  }
  if (b.contains('samsung')) {
    return (
      path: '设置 → 应用程序 → 右上角菜单 → 特殊访问权限 → 安装未知应用 → AI Pilot',
      extra: '开着“自动拦截程序”（Auto Blocker）的，需要先关闭。',
    );
  }
  return (path: '设置 → 应用 → 特殊应用权限 → 安装未知应用 → AI Pilot → 允许', extra: null);
}

/// 更新的主体内容：版本、说明、进度和按钮。提示框和整屏页面共用。
class AipUpdatePanel extends StatefulWidget {
  const AipUpdatePanel({
    super.key,
    required this.updater,
    this.brand = '',
    this.onLater,
    this.onClose,
  });

  final AipUpdater updater;

  /// 品牌和厂商（小写），用来选“允许安装未知应用”的说明。
  final String brand;

  /// “以后再说”。为空就不显示（强制更新）。
  final VoidCallback? onLater;

  /// “收起 / 知道了”。为空就不显示（强制更新的整屏页面）。
  final VoidCallback? onClose;

  /// 现在有几个面板显示在屏幕上（提示框开着时不重复弹）。
  static int visible = 0;

  @override
  State<AipUpdatePanel> createState() => _AipUpdatePanelState();
}

class _AipUpdatePanelState extends State<AipUpdatePanel> {
  @override
  void initState() {
    super.initState();
    AipUpdatePanel.visible++;
    widget.updater.addListener(_onChanged);
    widget.updater.markOffered();
  }

  @override
  void dispose() {
    AipUpdatePanel.visible--;
    widget.updater.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    widget.updater.markOffered();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final u = widget.updater;
    final c = u.candidate;
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurface.withValues(alpha: 0.62);
    if (c == null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            '已是最新版本',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 16),
          if (widget.onClose != null)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: widget.onClose,
                child: const Text('好'),
              ),
            ),
        ],
      );
    }
    final size = AipUpdater.sizeLabel(c.size);
    final mandatory = c.mandatory;
    final body = <Widget>[
      Text(
        mandatory ? '需要更新到 ${c.version}' : '有新版本 ${c.version}',
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: 4),
      Text(
        mandatory ? '这个版本必须更新后才能继续使用。安装包约 $size。' : '安装包约 $size。',
        style: TextStyle(fontSize: 13, color: muted),
      ),
      if (c.notes.trim().isNotEmpty) ...[
        const SizedBox(height: 12),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 160),
          child: SingleChildScrollView(
            child: Text(
              c.notes.trim(),
              style: const TextStyle(fontSize: 14, height: 1.5),
            ),
          ),
        ),
      ],
      const SizedBox(height: 16),
    ];
    final actions = <Widget>[];
    void note(String text) => body.add(
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Text(text, style: const TextStyle(fontSize: 14, height: 1.5)),
      ),
    );
    void small(String text) => body.add(
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Text(
          text,
          style: TextStyle(fontSize: 12, height: 1.45, color: muted),
        ),
      ),
    );
    Widget later() =>
        TextButton(onPressed: widget.onLater, child: const Text('以后再说'));
    Widget close(String label) =>
        TextButton(onPressed: widget.onClose, child: Text(label));

    switch (u.phase) {
      case AipUpdatePhase.none:
      case AipUpdatePhase.available:
      case AipUpdatePhase.error:
        if (u.notice != null) note(u.notice!);
        if (u.askCellular) {
          note('现在用的是移动数据，下载会消耗约 $size 流量。');
          actions
            ..add(
              TextButton(onPressed: u.declineCellular, child: const Text('取消')),
            )
            ..add(
              FilledButton(
                onPressed: () => unawaited(u.start(allowCellular: true)),
                child: const Text('用移动数据下载'),
              ),
            );
        } else {
          small('下载完成后会打开系统的安装界面，需要您在那里点一下“更新”。安卓系统不允许应用自己悄悄安装。');
          if (widget.onLater != null) actions.add(later());
          actions.add(
            FilledButton(
              onPressed: () => unawaited(u.start()),
              child: Text(
                u.phase == AipUpdatePhase.error
                    ? '重试'
                    : (u.received > 0 ? '继续下载' : '下载并安装'),
              ),
            ),
          );
        }
      case AipUpdatePhase.downloading:
        final v = c.size > 0 ? (u.received / c.size).clamp(0.0, 1.0) : null;
        body
          ..add(LinearProgressIndicator(value: v))
          ..add(const SizedBox(height: 8));
        small(
          '正在下载 ${AipUpdater.sizeLabel(u.received)} / $size。'
          '下载只在应用打开时进行，切到后台会暂停，回来自动继续。',
        );
        if (widget.onClose != null) actions.add(close('收起'));
      case AipUpdatePhase.verifying:
        body
          ..add(const LinearProgressIndicator())
          ..add(const SizedBox(height: 8));
        small('正在校验安装包…');
      case AipUpdatePhase.needPermission:
        final hint = aipInstallHint(widget.brand);
        note('安装包已经下好。第一次更新前，需要先允许 AI Pilot“安装未知应用”：点“去设置”，打开开关后返回，安装会自动继续。');
        small('如果没有直接跳到开关所在的页面，大致位置是：${hint.path}');
        if (hint.extra != null) small(hint.extra!);
        if (c.help != null) small(c.help!);
        if (u.notice != null) note(u.notice!);
        if (widget.onLater != null) actions.add(later());
        actions.add(
          FilledButton(
            onPressed: () => unawaited(u.openInstallSettings()),
            child: const Text('去设置'),
          ),
        );
      case AipUpdatePhase.ready:
        if (u.notice != null) note(u.notice!);
        small('安装包已经下好。点“安装”后在系统的安装界面上点“更新”。');
        if (widget.onLater != null) actions.add(later());
        actions.add(
          FilledButton(
            onPressed: () => unawaited(u.start()),
            child: const Text('安装'),
          ),
        );
      case AipUpdatePhase.installing:
        note('已打开系统的安装界面，请在那里点“更新”。装好后应用会自动关闭，重新打开就是新版本。');
        small('如果没有看到安装界面，可能被系统或手机管家拦截了，可以再点一次。');
        if (widget.onClose != null) actions.add(close('收起'));
        actions.add(
          OutlinedButton(
            onPressed: () => unawaited(u.start()),
            child: const Text('再次打开安装界面'),
          ),
        );
      case AipUpdatePhase.later:
        note(u.notice ?? '暂时无法下载更新，稍后会自动再试。');
        if (widget.onClose != null) actions.add(close('知道了'));
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ...body,
        if (actions.isNotEmpty)
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 4,
            children: actions,
          ),
      ],
    );
  }
}

/// 普通更新的提示框。
Future<void> showAipUpdateDialog(BuildContext context, AipUpdater updater) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dctx) => Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          child: SingleChildScrollView(
            child: AipUpdatePanel(
              updater: updater,
              brand: aipUpdateBrand,
              onLater: () {
                unawaited(updater.snooze());
                Navigator.of(dctx).pop();
              },
              onClose: () => Navigator.of(dctx).pop(),
            ),
          ),
        ),
      ),
    ),
  );
}

/// 这台手机的品牌（由 AipUpdateBinding 填好）。
String aipUpdateBrand = '';

/// 手动“检查更新”正在进行：这期间不让 [AipUpdateGate] 再自动弹一次提示框（否则会叠两个）。
bool _manualCheckOpen = false;

/// 设置里的“检查更新”。手动检查不看“以后再说”和“本次已提示”，
/// 有候选版本就打开提示框；没查成时说清楚原因。
Future<void> aipCheckForUpdate(BuildContext context) async {
  final updater = AipUpdater.instance;
  if (updater == null) {
    showAppSnackBar(
      context,
      message: '这个环境不支持应用内更新。',
      type: NotificationType.info,
    );
    return;
  }
  if (_manualCheckOpen) return;
  _manualCheckOpen = true;
  try {
    final ok = await updater.check();
    if (!context.mounted) return;
    if (!ok) {
      // 强制更新整屏已经挡着时不再叠提示；否则说清楚没查成的原因
      if (updater.blocking) return;
      final why = updater.checkError;
      showAppSnackBar(
        context,
        message: why == null ? '暂时无法检查更新，请稍后再试。' : '暂时无法检查更新：$why。',
        type: NotificationType.warning,
      );
      return;
    }
    if (updater.candidate != null) {
      // 强制更新由整屏页面接手，这里不再叠一层
      if (!updater.blocking) await showAipUpdateDialog(context, updater);
      return;
    }
    showAppSnackBar(
      context,
      message: '已是最新版本。',
      type: NotificationType.success,
    );
  } finally {
    _manualCheckOpen = false;
  }
}

/// “检查更新”那一行右边的小字：有新版本时显示版本号。
class AipUpdateBadge extends StatelessWidget {
  const AipUpdateBadge({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AipUpdater?>(
      valueListenable: AipUpdater.holder,
      builder: (context, updater, _) {
        if (updater == null) return const SizedBox.shrink();
        return ListenableBuilder(
          listenable: updater,
          builder: (context, _) {
            final cs = Theme.of(context).colorScheme;
            if (updater.checking) {
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: cs.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '正在检查…',
                    style: TextStyle(
                      fontSize: 13,
                      color: cs.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                ],
              );
            }
            final c = updater.candidate;
            if (c == null) return const SizedBox.shrink();
            return Text(
              '有新版本 ${c.version}',
              style: TextStyle(fontSize: 13, color: cs.primary),
            );
          },
        );
      },
    );
  }
}

/// 包在整个应用外面：
/// - 强制更新时整屏挡住（平台暂时不让下载时不挡）；
/// - 普通更新第一次出现时弹一次提示框；
/// - 安装包下好后需要用户去开“安装未知应用”而提示框已经收起时，重新弹出来。
class AipUpdateGate extends StatefulWidget {
  const AipUpdateGate({
    super.key,
    required this.navigatorKey,
    required this.child,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  @override
  State<AipUpdateGate> createState() => _AipUpdateGateState();
}

class _AipUpdateGateState extends State<AipUpdateGate> {
  AipUpdater? _updater;
  bool _dialogOpen = false;

  @override
  void initState() {
    super.initState();
    AipUpdater.holder.addListener(_attach);
    _attach();
  }

  @override
  void dispose() {
    AipUpdater.holder.removeListener(_attach);
    _updater?.removeListener(_onChanged);
    super.dispose();
  }

  void _attach() {
    final next = AipUpdater.instance;
    if (identical(next, _updater)) return;
    _updater?.removeListener(_onChanged);
    _updater = next;
    next?.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onChanged());
  }

  void _onChanged() {
    if (!mounted) return;
    setState(() {});
    // 手动“检查更新”自己会打开提示框，这里不再叠一个
    if (_manualCheckOpen) return;
    final u = _updater;
    if (u == null || u.blocking || _dialogOpen) return;
    final wantsAttention =
        u.phase == AipUpdatePhase.needPermission && AipUpdatePanel.visible == 0;
    if (!u.shouldPrompt && !wantsAttention) return;
    final ctx = widget.navigatorKey.currentState?.overlay?.context;
    if (ctx == null) return;
    u.markPrompted();
    _dialogOpen = true;
    unawaited(
      showAipUpdateDialog(ctx, u).whenComplete(() => _dialogOpen = false),
    );
  }

  @override
  Widget build(BuildContext context) {
    final u = _updater;
    if (u == null || !u.blocking) return widget.child;
    final cs = Theme.of(context).colorScheme;
    return Stack(
      children: [
        // 挡住的时候下面的界面不响应点按、不被读屏读到
        ExcludeSemantics(child: AbsorbPointer(child: widget.child)),
        Positioned.fill(
          child: Material(
            color: cs.surface,
            child: SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Center(child: AipLogo(width: 140)),
                        const SizedBox(height: 28),
                        AipUpdatePanel(updater: u, brand: aipUpdateBrand),
                      ],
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
