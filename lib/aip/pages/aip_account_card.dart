// 设置页顶部的账号卡片：当前登录的账号、余额、今日用量、退出登录。
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../shared/widgets/section_card.dart';
import '../../utils/platform_utils.dart';
import '../aip_session.dart';
import '../aip_telemetry.dart';
import '../aip_usage.dart';

/// 退出登录：清掉凭证，然后重启应用回到登录页。
/// 数据库在进程里只能打开一次，换账号要换数据目录，所以用重启。
Future<void> aipLogoutAndRestart() async {
  // 退出上报要在清凭证之前（内容是退出前的账号编号和密钥编号）；最多等 3 秒，
  // 发不出去的已经存进待发队列，下次启动补发。
  try {
    await AipTelemetry.instance?.reportLogout().timeout(
      const Duration(seconds: 3),
      onTimeout: () {},
    );
  } catch (_) {}
  await AipSession.instance.logout();
  try {
    await PlatformUtils.restartApp();
  } catch (_) {
    exit(0);
  }
}

Future<void> confirmAipLogout(BuildContext context) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('退出登录'),
      content: const Text(
        '退出后会清除这台手机上的登录凭证，应用将重新打开到登录页。\n\n聊天记录不会删除，再次登录同一账号即可看到。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('退出登录'),
        ),
      ],
    ),
  );
  if (ok == true) await aipLogoutAndRestart();
}

class AipAccountCard extends StatefulWidget {
  const AipAccountCard({super.key});

  @override
  State<AipAccountCard> createState() => _AipAccountCardState();
}

class _AipAccountCardState extends State<AipAccountCard> {
  AipUsage? _usage;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    AipUsage? usage;
    try {
      usage = await fetchAipUsage(AipSession.instance);
    } catch (_) {
      // 登录失效由全局的提示处理；这里只是不显示数字
    }
    if (!mounted) return;
    setState(() {
      _usage = usage;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final session = AipSession.instance;
    final muted = cs.onSurface.withValues(alpha: 0.6);
    final usage = _usage;

    Widget stat(String label, String value) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 12, color: muted)),
          const SizedBox(height: 4),
          Text(
            value,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: cs.onSurface,
            ),
          ),
        ],
      ),
    );

    return SectionCard(
      crossAxisAlignment: CrossAxisAlignment.start,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 8, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  session.keyMode
                      ? LucideIcons.keyRound
                      : LucideIcons.circleUser,
                  size: 20,
                  color: cs.onSurface,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        session.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        session.keyMode ? '使用 API 密钥登录' : '使用平台账号登录',
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '刷新',
                  onPressed: _loading ? null : _refresh,
                  icon: _loading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(LucideIcons.refreshCw, size: 18),
                ),
              ],
            ),
            if (usage != null) ...[
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Row(
                  children: [
                    if (usage.balance != null)
                      stat(
                        session.keyMode ? '密钥剩余额度' : '账号余额',
                        formatUsd(usage.balance!),
                      ),
                    stat('今日用量', formatUsd(usage.todayCost)),
                    stat('今日 Token', formatTokens(usage.todayTokens)),
                  ],
                ),
              ),
            ] else if (!_loading && !session.keyMode) ...[
              const SizedBox(height: 10),
              Text(
                '暂时查不到余额和用量，请稍后刷新。',
                style: TextStyle(fontSize: 12, color: muted),
              ),
            ],
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  foregroundColor: cs.error,
                ),
                onPressed: () => confirmAipLogout(context),
                icon: const Icon(LucideIcons.logOut, size: 16),
                label: const Text('退出登录'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 登录失效（续期被平台拒绝）时弹一次提示，带用户回登录页。
class AipSessionWatcher extends StatefulWidget {
  const AipSessionWatcher({
    super.key,
    required this.navigatorKey,
    required this.child,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  @override
  State<AipSessionWatcher> createState() => _AipSessionWatcherState();
}

class _AipSessionWatcherState extends State<AipSessionWatcher> {
  /// 已经为哪个序号弹过提示了。0.2.15：不随“稍后”复位——同一批失败只弹一次，
  /// 之后又有请求失败（序号变了）才会再弹。
  int _shownSeq = 0;
  bool _dialogOpen = false;
  int _dialogToken = 0;

  @override
  void initState() {
    super.initState();
    AipSession.instance.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onChanged());
  }

  @override
  void dispose() {
    AipSession.instance.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    final session = AipSession.instance;
    if (!session.sessionLost ||
        _dialogOpen ||
        _shownSeq == session.sessionLostSeq) {
      return;
    }
    final ctx = widget.navigatorKey.currentState?.overlay?.context;
    if (ctx == null) return;
    _shownSeq = session.sessionLostSeq;
    _dialogOpen = true;
    final token = ++_dialogToken;
    // 只有当前这个弹窗才能把 _dialogOpen 放回 false（旧弹窗收尾时不会误清新弹窗的状态）
    void closed() {
      if (token == _dialogToken && _dialogOpen) _dialogOpen = false;
    }

    unawaited(
      showDialog<void>(
        context: ctx,
        barrierDismissible: false,
        builder: (dctx) => AlertDialog(
          title: const Text('需要重新登录'),
          content: Text(session.sessionLostText),
          actions: [
            TextButton(
              onPressed: () {
                // 0.2.15：点“稍后”立刻允许之后新的失败再提示（不等弹窗收尾动画）
                closed();
                Navigator.of(dctx).pop();
              },
              child: const Text('稍后'),
            ),
            TextButton(
              onPressed: () {
                closed();
                Navigator.of(dctx).pop();
                aipLogoutAndRestart();
              },
              child: const Text('重新登录'),
            ),
          ],
        ),
      ).whenComplete(closed),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
