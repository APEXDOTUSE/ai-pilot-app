// AI Pilot（0.2.9）：“Pilot 配置”里的号池额度卡片（桌面版 1.7.2 概览页同名卡片的手机版）。
// 每个平台一格，5 小时和每周两条进度条，按剩余百分比显示；只列有数据的平台；没有数据时不显示。
// 规则（30 秒节流、304 缓存、失败退避）都在 aip_pool.dart；这里只负责画和定时刷新。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../icons/lucide_adapter.dart';
import '../../theme/app_font_weights.dart';
import '../aip_pool.dart';

class AipPoolCard extends StatefulWidget {
  const AipPoolCard({super.key, this.client});

  final AipPoolClient? client;

  @override
  State<AipPoolCard> createState() => _AipPoolCardState();
}

class _AipPoolCardState extends State<AipPoolCard> {
  static const Duration _old = Duration(minutes: 10);
  static const Duration _hide = Duration(minutes: 60);

  AipPoolClient get _client => widget.client ?? AipPoolClient.instance;

  AipPoolResult? _res;
  bool _loading = false;
  DateTime? _nextAt;
  Timer? _ticker;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _ticker = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!mounted) return;
      final next = _nextAt;
      if (next == null || !DateTime.now().isBefore(next)) {
        unawaited(_load());
      } else {
        setState(() {}); // 更新“x 分钟前”
      }
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _load({bool force = false}) async {
    if (_busy) return;
    _busy = true;
    if (_res == null && mounted) setState(() => _loading = true);
    AipPoolResult? r;
    try {
      r = await _client.get(force: force);
    } catch (_) {
      r = null;
    }
    _busy = false;
    if (!mounted) return;
    final now = DateTime.now();
    final res = r ?? _res;
    final nextS = res?.data?.nextS ?? AipPoolClient.nextDef;
    setState(() {
      _loading = false;
      if (r != null) _res = r;
      _nextAt = (res != null && res.error.isEmpty)
          ? now.add(Duration(seconds: nextS))
          : (res?.nextTry != null && res!.nextTry!.isAfter(now.add(const Duration(seconds: 60)))
                ? res.nextTry
                : now.add(const Duration(seconds: 60)));
    });
  }

  String _ago(Duration d) {
    final m = d.inMinutes;
    if (m < 1) return '刚刚';
    if (m < 60) return '$m 分钟前';
    if (m < 1440) return '${m ~/ 60} 小时前';
    return '${m ~/ 1440} 天前';
  }

  String _reset(DateTime? at) {
    if (at == null) return '';
    final d = at.difference(DateTime.now());
    if (d.isNegative) return '';
    if (d.inMinutes < 60) return '${d.inMinutes < 1 ? 1 : d.inMinutes} 分钟后重置';
    if (d.inHours < 24) return '${d.inHours} 小时后重置';
    return '${d.inDays} 天后重置';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final res = _res;
    final data = res?.data;
    final now = DateTime.now();
    final okAt = res?.okAt;
    final hide =
        data == null ||
        data.pools.isEmpty ||
        okAt == null ||
        now.difference(okAt) > _hide;
    if (hide) {
      if (_loading) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
          child: Text(
            '正在获取号池额度…',
            style: TextStyle(
              fontSize: 13,
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        );
      }
      return const SizedBox.shrink();
    }
    final stale =
        data.stale ||
        now.difference(okAt) > _old ||
        data.pools.every((p) => p.state == 'unknown');
    final upd = data.updatedAt ?? okAt;
    final note = stale
        ? '${_ago(now.difference(upd))}的数据'
        : '${_ago(now.difference(upd))}更新';
    final fg = stale ? cs.onSurface.withValues(alpha: 0.55) : cs.onSurface;

    return Container(
      key: const ValueKey('aip-pool-card'),
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Lucide.Activity, size: 18, color: fg),
              const SizedBox(width: 8),
              Text(
                '号池额度',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: AppFontWeights.semibold,
                  color: fg,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  note,
                  key: const ValueKey('aip-pool-note'),
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurface.withValues(alpha: 0.55),
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('aip-pool-refresh'),
                tooltip: '刷新',
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                color: fg,
                onPressed: () => unawaited(_load(force: true)),
                icon: const Icon(Lucide.RefreshCw),
              ),
            ],
          ),
          const SizedBox(height: 4),
          for (final p in data.pools)
            Padding(
              padding: const EdgeInsets.only(bottom: 10, right: 4),
              child: _PoolRow(
                platform: p,
                gray: stale || p.state == 'unknown',
                reset: _reset,
                fg: fg,
              ),
            ),
        ],
      ),
    );
  }
}

class _PoolRow extends StatelessWidget {
  const _PoolRow({
    required this.platform,
    required this.gray,
    required this.reset,
    required this.fg,
  });

  final AipPoolPlatform platform;
  final bool gray;
  final String Function(DateTime?) reset;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      key: ValueKey('aip-pool-${platform.id}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                platform.name,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: AppFontWeights.semibold,
                  color: fg,
                ),
              ),
            ),
            if (platform.state == 'down' && !gray)
              Text(
                '暂不可用',
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.error,
                  fontWeight: AppFontWeights.semibold,
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        if (platform.h5 != null)
          _PoolBar(label: '5 小时', w: platform.h5!, gray: gray, reset: reset, fg: fg),
        if (platform.week != null)
          _PoolBar(label: '每周', w: platform.week!, gray: gray, reset: reset, fg: fg),
      ],
    );
  }
}

class _PoolBar extends StatelessWidget {
  const _PoolBar({
    required this.label,
    required this.w,
    required this.gray,
    required this.reset,
    required this.fg,
  });

  final String label;
  final AipPoolWindow w;
  final bool gray;
  final String Function(DateTime?) reset;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final r = w.remain;
    final Color color;
    if (gray) {
      color = cs.onSurface.withValues(alpha: 0.35);
    } else if (r < 5) {
      color = cs.error;
    } else if (r < 20) {
      color = Colors.orange;
    } else {
      color = cs.primary;
    }
    final resetText = reset(w.resetAt);
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        children: [
          SizedBox(
            width: 44,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.65),
              ),
            ),
          ),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: LinearProgressIndicator(
                key: ValueKey('aip-pool-bar-$label-${w.remain}'),
                value: r / 100,
                minHeight: 6,
                backgroundColor: cs.onSurface.withValues(alpha: 0.10),
                valueColor: AlwaysStoppedAnimation<Color>(color),
              ),
            ),
          ),
          SizedBox(
            width: 42,
            child: Text(
              '$r%',
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 12,
                fontWeight: AppFontWeights.semibold,
                color: gray ? color : (r < 20 ? color : fg),
              ),
            ),
          ),
          SizedBox(
            width: 88,
            child: Text(
              resetText,
              textAlign: TextAlign.right,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
