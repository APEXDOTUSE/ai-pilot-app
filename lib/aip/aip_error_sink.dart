// 错误计数的入口：各处出错时调一下，手机端上报（aip_telemetry.dart）把它们按错误代码计数。
// 只记代码、发生在哪一步、HTTP 状态和模型名；**不记错误原文**（里面可能有用户输入的片段）。
// 上报没启用（测试、桌面）时 handler 为空，这里什么都不做。
import 'package:dio/dio.dart';

abstract final class AipErrorSink {
  static void Function(String code, String where, {int? http, String? model})?
  handler;

  static void report(String code, String where, {int? http, String? model}) {
    final h = handler;
    if (h == null) return;
    try {
      h(code, where, http: http, model: model);
    } catch (_) {
      // 计数失败不影响正常流程
    }
  }

  /// 请求发生在哪一步（按路径判断）。
  static String whereOf(String path) {
    if (path.contains('/auth/')) return 'login';
    if (path.endsWith('/models')) return 'models';
    if (path.contains('/keys') || path.contains('/groups')) return 'keys';
    if (path.contains('/usage') || path.contains('/user/profile')) {
      return 'usage';
    }
    if (path.endsWith('/messages') ||
        path.endsWith('/chat/completions') ||
        path.endsWith('/responses')) {
      return 'chat';
    }
    return 'other';
  }

  /// 网关返回的 HTTP 错误对应的代码。[reason] 是网关给的原因（可为空）。
  static String codeOfHttp(int status, String reason) {
    if (reason == 'INSUFFICIENT_BALANCE') return 'BALANCE';
    if (reason == 'USER_INACTIVE') return 'ACCOUNT';
    if (status == 401) return 'BAD_KEY';
    return 'HTTP_$status';
  }

  /// 聊天请求连不上、中断（用户自己点停止的不算）。
  static void reportTransport(Object cause, Uri uri) {
    if (handler == null) return;
    if (cause is DioException && cause.type == DioExceptionType.cancel) return;
    report('NET', whereOf(uri.path));
  }
}
