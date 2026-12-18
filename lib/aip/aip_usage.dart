// 余额和今日用量。平台账号登录：读账号资料和用量概览；
// API 密钥登录：读这把密钥自己的用量（/v1/usage），查不到就不显示。
import 'aip_session.dart';
import 'gateway_api.dart';

class AipUsage {
  const AipUsage({
    required this.balance,
    required this.todayCost,
    required this.todayTokens,
    required this.todayRequests,
  });

  /// 余额（美元）。null 表示不显示：密钥登录且密钥没有单独的额度时，
  /// 不露出所属账号的余额（和桌面端一致）。
  final double? balance;
  final double todayCost;
  final int todayTokens;
  final int todayRequests;
}

double _num(Object? v) => v is num ? v.toDouble() : 0;
int _int(Object? v) => v is num ? v.toInt() : 0;

/// 查不到时返回 null（界面不显示这一块）。登录失效的错误照常抛出。
Future<AipUsage?> fetchAipUsage(AipSession session) async {
  if (!session.isLoggedIn) return null;
  if (!session.keyMode) {
    try {
      final r = await Future.wait([
        session.call('GET', '/user/profile'),
        session.call('GET', '/usage/dashboard/stats'),
      ]);
      final profile = r[0] is Map ? r[0] as Map : const {};
      final stats = r[1] is Map ? r[1] as Map : const {};
      return AipUsage(
        balance: _num(profile['balance']),
        todayCost: _num(stats['today_actual_cost']),
        todayTokens: _int(stats['today_tokens']),
        todayRequests: _int(stats['today_requests']),
      );
    } on ApiError catch (e) {
      if (e.code == 'NO_SESSION') rethrow;
      return null;
    }
  }
  // 密钥登录：两个服务商可能是同一把密钥，只查一次
  final keys = <String>{
    for (final app in AipApp.values)
      if (session.keyFor(app).isNotEmpty) session.keyFor(app),
  };
  double cost = 0;
  int tokens = 0, requests = 0;
  double? quota;
  var got = false;
  for (final key in keys) {
    try {
      final r = await session.api.keyUsage(key);
      got = true;
      final usage = r['usage'] is Map ? r['usage'] as Map : const {};
      final today = usage['today'] is Map ? usage['today'] as Map : const {};
      cost += _num(today['actual_cost']);
      tokens += _int(today['total_tokens']);
      requests += _int(today['requests']);
      // 有限额的密钥：剩余额度
      final mode = r['mode'];
      if (mode is String && mode != 'unrestricted' && r['remaining'] is num) {
        quota = (quota ?? 0) + _num(r['remaining']);
      }
    } on ApiError {
      // 这把查不到就跳过
    }
  }
  if (!got) return null;
  return AipUsage(
    balance: quota,
    todayCost: cost,
    todayTokens: tokens,
    todayRequests: requests,
  );
}

/// 金额显示：$12.34；不足一分钱时多留两位。
String formatUsd(double v) {
  if (v != 0 && v.abs() < 0.01) return '\$${v.toStringAsFixed(4)}';
  return '\$${v.toStringAsFixed(2)}';
}

String formatTokens(int n) {
  if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(2)} 亿';
  if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)} 万';
  return '$n';
}
