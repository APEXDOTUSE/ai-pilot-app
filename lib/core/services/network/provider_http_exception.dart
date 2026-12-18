// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-17. See MODIFICATIONS.md.
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../../aip/aip_error_sink.dart';
import '../../../aip/aip_image_wire.dart';
import '../../../aip/gateway_api.dart';

/// AI Pilot：网关给出明确原因时，在原始错误后面补一句中文说明。
String _aipHint(int status, String body) {
  final reason = gatewayReason(body);
  // 顺带给错误计数记一笔（只记代码和状态，不记正文）
  AipErrorSink.report(
    AipErrorSink.codeOfHttp(status, reason),
    'chat',
    http: status,
  );
  if (reason == 'INSUFFICIENT_BALANCE') return '\n\n$kBalanceText';
  if (reason == 'USER_INACTIVE') return '\n\n$kInactiveText';
  if (status == 401) {
    return '\n\nAPI 密钥无效或已停用。请到“设置 → 刷新模型列表”重新核对；仍然不行请退出后重新登录。';
  }
  // 请求太大（413）、图片太大 / 尺寸超限 / 读不了：换成人话
  return aipImageErrorHint(status, body);
}

/// Keep the provider's retry verdict when converting an HTTP error response.
class ProviderHttpException extends HttpException {
  ProviderHttpException(http.BaseResponse response, String body)
    : statusCode = response.statusCode,
      headers = Map.unmodifiable(response.headers),
      bodyReadError = null,
      super(
        'HTTP ${response.statusCode}: $body${_aipHint(response.statusCode, body)}',
      );

  ProviderHttpException.bodyReadFailure(
    this.statusCode,
    Map<String, String> headers,
    Object error,
  ) : headers = Map.unmodifiable(headers),
      bodyReadError = error,
      super('HTTP $statusCode: $error');

  final int statusCode;
  final Map<String, String> headers;

  /// Preserve network retry/cancellation policy when the error body itself
  /// failed, while retaining the HTTP response's explicit no-retry verdict.
  final Object? bodyReadError;

  bool get prohibitsRetry => headers.entries.any(
    (entry) =>
        entry.key.toLowerCase() == 'x-should-retry' &&
        entry.value.trim().toLowerCase() == 'false',
  );
}
