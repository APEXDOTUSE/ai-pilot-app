// AI Pilot：模型那边（上游）的常见报错——过载 / 繁忙、限流、出错——换成人话。
//
// 这类报错有两种来路，Claude 和 GPT 的格式都要认：
//   1. HTTP 状态码不是 200：529 / 503 / 502 / 429 / 500……（正文是 JSON）
//   2. HTTP 200 之后在流里出现的一行错误，例如
//        data: {"error":{"type":"upstream_error","message":"Our servers are currently overloaded. …"}}
//        event: error / data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
//      这种不能靠状态码判断，只能看内容。上游的解码器把它变成
//      HttpException('Provider error (类型): 说明')——“Provider error (…)”这个前缀是 App 自己拼的，
//      不给用户看。
//
// 给用户看的是一句人话；服务端的原文收进可以展开的“详情”里。
// “过载 / 繁忙”这一类在还没显示任何回复内容时自动重试（见 [AipUpstreamErrors.busyRetry]）。
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../core/models/auto_retry_options.dart';
import '../core/services/api/retry_policy.dart' show httpStatusFromError;

enum AipUpstreamKind {
  /// 过载 / 繁忙 / 暂时不可用（会自动重试）。
  busy,

  /// 限流：请求太频繁、同时进行的请求太多。
  rateLimited,

  /// 上游出错了（不属于上面两种）。
  failed,
}

class AipUpstreamError {
  const AipUpstreamError(this.kind, this.raw);

  final AipUpstreamKind kind;

  /// 服务端给的原文（去掉了 App 自己拼的“HttpException: Provider error (…)”前缀）。
  final String raw;

  /// 一句人话。[retries]：已经自动重试过几次（0 = 没重试过）。
  String summary({int retries = 0}) {
    switch (kind) {
      case AipUpstreamKind.busy:
        final hint = '请稍后重试；如果一直这样，检查一下当前分组是否可用，'
            '或在“Pilot 配置”里试试开关“Claude Code 模拟”。';
        return retries > 0
            ? '模型那边暂时繁忙（503 / 过载），已经自动重试了 $retries 次还是不行。$hint'
            : '模型那边暂时繁忙（503 / 过载）。$hint';
      case AipUpstreamKind.rateLimited:
        return '请求太频繁，模型那边暂时限流了。请等一会儿再试，或者换个模型。';
      case AipUpstreamKind.failed:
        return '模型那边出了点问题，这次没有答出来。请稍后重试，或者换个模型。';
    }
  }

  /// 写进回复气泡里的内容：一句人话 + 可以展开的“详情”（服务端的原文）。
  String message({int retries = 0}) {
    final text = raw.trim();
    if (text.isEmpty) return summary(retries: retries);
    // 代码围栏要比原文里最长的一串反引号还长，原文才不会把围栏提前关掉
    var longest = 0;
    for (final m in RegExp(r'`+').allMatches(text)) {
      if (m.end - m.start > longest) longest = m.end - m.start;
    }
    final fence = '`' * (longest < 3 ? 3 : longest + 1);
    return '${summary(retries: retries)}\n\n'
        '<details>\n<summary>${AipUpstreamErrors.detailsLabel}</summary>\n\n'
        '$fence\n$text\n$fence\n\n'
        '</details>';
  }
}

abstract final class AipUpstreamErrors {
  /// “详情”那一行的字。
  static const String detailsLabel = '详情';

  /// 等着自动重试时，回复气泡里显示的字。
  static const String retryingText = '模型那边繁忙，正在重试…';

  /// 过载 / 繁忙时的自动重试：还没显示任何回复内容时最多重试 2 次，先等 3 秒，再等 10 秒。
  /// 只用这里的时间表；判断“该不该重试”用 [isBusy]，不看下面这几项关键词 / 状态码。
  static AutoRetryOptions get busyRetry => debugBusyRetry ?? _busyRetry;

  /// 仅测试用：换掉重试的时间表（测试里不能真等 13 秒）。
  @visibleForTesting
  static AutoRetryOptions? debugBusyRetry;

  static final AutoRetryOptions _busyRetry = AutoRetryOptions(
    enabled: true,
    maxRetries: 2,
    initialDelayMs: 3000,
    // 第二次：3 秒 × 4 = 12 秒，被上限压到 10 秒
    multiplier: 4,
    maxDelayMs: 10000,
    jitter: false,
    retryOnNetworkError: false,
    retryStatusCodes: const <int>{},
    retryKeywords: const <String>[],
    stopKeywords: const <String>[],
  );

  // 这些有更具体的说明（余额不足、账号停用、密钥无效……），不归这里管
  static final RegExp _notOurs = RegExp(
    r'insufficient|exceeded your current quota|credit balance|billing hard limit|'
    r'user_inactive|invalid[_ ]api[_ ]key|invalid x-api-key|unauthorized|'
    r'authentication_error|余额|额度|欠费',
  );

  static final RegExp _busy = RegExp(
    r'overload|service[_ ]unavailable|temporarily unavailable|'
    r'currently unavailable|at capacity|over capacity|capacity exceeded|'
    r'no available (account|channel|upstream|key)|bad gateway|'
    r'繁忙|过载|负载过高|拥挤',
  );

  static final RegExp _rate = RegExp(
    r'rate[_ ]limit|ratelimit|too many requests|too_many_requests|'
    r'requests per minute|tokens per minute|限流|频繁|并发',
  );

  static final RegExp _failed = RegExp(
    r'upstream_error|upstream error|upstream request failed|api_error|'
    r'server_error|internal_server_error|internal server error|'
    r'response\.failed|gateway timeout',
  );

  static final RegExp _prefix = RegExp(
    r'^(?:HttpException: )?Provider error(?: \(([^)]*)\))?: ?',
  );

  /// 是不是“模型那边”的这几类报错；不是就返回 null（照原来的方式显示）。
  static AipUpstreamError? classify(Object error) {
    final text = error.toString();
    final status = httpStatusFromError(error);
    // 只认两种：带 HTTP 状态码的，和流里认出来的（Provider error …）
    if (status == null && !text.contains('Provider error')) return null;
    if (status == 401 || status == 402 || status == 403) return null;
    final lower = text.toLowerCase();
    if (_notOurs.hasMatch(lower)) return null;
    final AipUpstreamKind kind;
    if (_busy.hasMatch(lower)) {
      kind = AipUpstreamKind.busy;
    } else if (status == 429 || _rate.hasMatch(lower)) {
      kind = AipUpstreamKind.rateLimited;
    } else if (status == 529 || status == 503 || status == 502) {
      kind = AipUpstreamKind.busy;
    } else if (status == 500 ||
        status == 504 ||
        (status != null && status >= 520 && status <= 524) ||
        _failed.hasMatch(lower)) {
      kind = AipUpstreamKind.failed;
    } else {
      return null;
    }
    return AipUpstreamError(kind, rawOf(text));
  }

  /// 过载 / 繁忙这一类（值得等几秒再试一次的）。
  static bool isBusy(Object error) =>
      classify(error)?.kind == AipUpstreamKind.busy;

  /// 去掉 App 自己拼的前缀，留下服务端给的内容：
  ///   HttpException: Provider error (upstream_error): Our servers … → upstream_error: Our servers …
  ///   HttpException: HTTP 529: {…}                                  → HTTP 529: {…}
  static String rawOf(String text) {
    var out = text.trim();
    final m = _prefix.firstMatch(out);
    if (m != null) {
      final code = (m.group(1) ?? '').trim();
      out = '${code.isEmpty ? '' : '$code: '}${out.substring(m.end)}';
    } else if (out.startsWith('HttpException: ')) {
      out = out.substring('HttpException: '.length);
    }
    return out.trim();
  }
}
