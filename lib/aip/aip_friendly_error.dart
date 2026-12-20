// AI Pilot（0.2.9）：常见请求失败的中文原因 + 建议。
//
// 已有的 AipUpstreamErrors 管“过载 / 限流 / 上游出错”；这里补上它不管的几类：
//   - 余额不足 / 额度用完（402、403、insufficient_quota、billing…）
//   - 密钥无效 / 失效（401、invalid_api_key、authentication_error…）
//   - 网络连不上（SocketException、DNS、连接被拒 / 重置、握手中断…）
//   - 503 / 繁忙时的建议里提醒检查分组或“Claude Code 模拟”开关（见 AipUpstreamError.summary）
// 返回的 message 和 AipUpstreamErrors 一样：一句人话 + 可展开的“详情”（服务端原文）。
import 'dart:io';

import '../core/services/api/retry_policy.dart' show httpStatusFromError;
import '../core/services/network/provider_http_exception.dart';
import 'aip_upstream_error.dart';

enum AipFriendlyKind { balance, invalidKey, network, forbidden }

class AipFriendlyError {
  const AipFriendlyError(this.kind, this.raw);

  final AipFriendlyKind kind;
  final String raw;

  String get summary {
    switch (kind) {
      case AipFriendlyKind.balance:
        return '账号额度不足或已用完。请到平台查看余额 / 额度，或换一个分组后再试。';
      case AipFriendlyKind.invalidKey:
        return '密钥无效或已失效。请在“Pilot 配置”里重新登录，或检查当前密钥是否被停用。';
      case AipFriendlyKind.network:
        return '网络连不上服务器。请检查网络（或代理）后点“重新生成”。';
      case AipFriendlyKind.forbidden:
        return '这次请求被拒绝了（403）。请检查当前账号是否有这个分组的权限，或在“Pilot 配置”里切换分组后再试。';
    }
  }

  String message() {
    final text = raw.trim();
    if (text.isEmpty) return summary;
    var longest = 0;
    for (final m in RegExp(r'`+').allMatches(text)) {
      if (m.end - m.start > longest) longest = m.end - m.start;
    }
    final fence = '`' * (longest < 3 ? 3 : longest + 1);
    return '$summary\n\n'
        '<details>\n<summary>${AipUpstreamErrors.detailsLabel}</summary>\n\n'
        '$fence\n$text\n$fence\n\n'
        '</details>';
  }
}

abstract final class AipFriendlyErrors {
  static final RegExp _balance = RegExp(
    r'insufficient[_ ]?(quota|balance|funds|credit)|exceeded your current quota|'
    r'credit balance|billing hard limit|payment required|余额|额度不足|额度已用|欠费|充值',
    caseSensitive: false,
  );

  static final RegExp _key = RegExp(
    r'invalid[_ ]api[_ ]key|invalid x-api-key|incorrect api key|'
    r'authentication_error|invalid[_ ]token|token (expired|invalid)|'
    r'unauthorized|密钥无效|密钥已失效|登录已过期',
    caseSensitive: false,
  );

  static final RegExp _network = RegExp(
    r'socketexception|failed host lookup|connection refused|connection reset|'
    r'connection closed|network is unreachable|no route to host|'
    r'handshakeexception|handshake error|connection terminated|'
    r'clientexception.*(failed|closed|reset)|connection error',
    caseSensitive: false,
  );

  /// 不是这几类时返回 null（交给别的处理）。
  static AipFriendlyError? classify(Object error) {
    final text = error.toString();
    final lower = text.toLowerCase();
    final status = httpStatusFromError(error);
    if (_balance.hasMatch(lower) || status == 402) {
      return AipFriendlyError(AipFriendlyKind.balance, text);
    }
    if (status == 401 || _key.hasMatch(lower)) {
      return AipFriendlyError(AipFriendlyKind.invalidKey, text);
    }
    if (status == 403) {
      return AipFriendlyError(AipFriendlyKind.forbidden, text);
    }
    // ProviderHttpException 是 HTTP 回应（状态码不对），不是网络连不上：
    // 剩下的 5xx / 429 等交给 AipUpstreamErrors / 通用错误处理，别误报成“网络连不上”。
    if (error is ProviderHttpException) return null;
    if (error is SocketException ||
        error is HandshakeException ||
        error is HttpException ||
        _network.hasMatch(lower)) {
      return AipFriendlyError(AipFriendlyKind.network, text);
    }
    return null;
  }
}
