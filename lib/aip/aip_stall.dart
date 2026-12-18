// 连接卡死的处理：规则都在这里。
//
// 以前主对话的请求没有任何超时：连接建不起来、或者连上后对面不再发数据，
// 这条回复就一直停在“生成中”，前台服务和唤醒锁也跟着一直占着。
// 现在分三层：
//   1. 请求本身（Dart）：连不上超过 [connect]、或连续 [idleFor] 没收到任何字节，判失败，
//      走原有的失败路径（消息显示错误、前台服务停、唤醒锁放、在后台时发失败通知）。
//      “没收到任何字节”是在网络层量的：上游的心跳、思考过程都算数据，所以正常的长思考不会被误判。
//   2. 心跳（Dart → 原生）：有回复在生成时，每 [heartbeat] 向原生侧同步一次。
//      原生侧每次收到同步就把唤醒锁续到 [watchdogSeconds] 之后。
//   3. 看门狗（原生）：超过 [watchdogSeconds] 没收到同步（Dart 这边卡死或没了），
//      原生侧自己停掉前台服务、放掉唤醒锁，并通知 Dart 把这些回复标成“被打断”。
import 'package:dio/dio.dart';

import '../core/services/network/dio_http_client.dart';

abstract final class AipStall {
  /// 建立连接最多等多久。
  static const Duration connect = Duration(seconds: 60);

  /// Claude（Anthropic 流式格式，上游隔一会儿就有心跳事件）：连续这么久一个字节都没有就判失败。
  static const Duration idleClaude = Duration(minutes: 3);

  /// 其他流式接口（GPT）：思考期间上游可能一个字节都不发，放宽一些，免得把正常的长思考判成失败。
  static const Duration idleOther = Duration(minutes: 10);

  /// 非流式请求：整段回复生成完才有第一个字节。
  static const Duration idleNonStream = Duration(minutes: 10);

  /// 仅自检 / 测试用：把上面的“没数据多久判失败”统一改成这个值。
  static Duration? debugIdleOverride;

  /// 仅自检 / 测试用：关掉 Dart → 原生的心跳，用来验证原生看门狗。
  static bool debugHeartbeatDisabled = false;

  /// 仅自检 / 测试用：原生看门狗的秒数。
  static int? debugWatchdogSeconds;

  static Duration idleFor({required bool claude, required bool stream}) =>
      debugIdleOverride ??
      (!stream
          ? idleNonStream
          : claude
          ? idleClaude
          : idleOther);

  /// Dart → 原生的心跳间隔。
  static const Duration heartbeat = Duration(seconds: 45);

  /// 原生看门狗：这么多秒没收到同步就停服务。必须明显大于 [heartbeat]。
  static int get watchdogSeconds => debugWatchdogSeconds ?? 180;

  /// 这个错误是不是“连接卡死”（连不上 / 没数据超时）。是的话返回超时的类型。
  static DioExceptionType? stallTypeOf(Object? error) {
    Object? e = error;
    for (var depth = 0; depth < 4 && e != null; depth++) {
      if (e is DioException) {
        if (e.type == DioExceptionType.receiveTimeout ||
            e.type == DioExceptionType.connectionTimeout) {
          return e.type;
        }
        e = e.error;
      } else if (e is TransportClientException) {
        e = e.cause;
      } else {
        break;
      }
    }
    return null;
  }

  /// 给用户看的说明；不是这类错误时返回 null。
  static String? describe(Object? error) {
    final type = stallTypeOf(error);
    if (type == null) return null;
    Duration? limit;
    Object? e = error;
    for (var depth = 0; depth < 4 && e != null; depth++) {
      if (e is DioException) {
        limit =
            e.requestOptions.receiveTimeout ?? e.requestOptions.connectTimeout;
        if (type == DioExceptionType.connectionTimeout) {
          limit = e.requestOptions.connectTimeout ?? limit;
        }
        break;
      }
      e = e is TransportClientException ? e.cause : null;
    }
    if (type == DioExceptionType.connectionTimeout) {
      return '连不上服务器（等了 ${_span(limit ?? connect)}）。请检查网络后点“重新生成”。';
    }
    return '已经 ${_span(limit ?? idleClaude)}没有收到新的回复内容，连接可能已经断开，这次回复已停止。'
        '已经生成的内容保留在上面，可以点“重新生成”。';
  }

  static String _span(Duration d) =>
      d.inSeconds < 120 ? '${d.inSeconds} 秒' : '${d.inMinutes} 分钟';
}
