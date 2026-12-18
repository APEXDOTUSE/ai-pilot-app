// 这台手机的机型名称，只用在专用密钥的名称里（例如“Xiaomi 23049PCD8C”）。
import 'package:flutter/services.dart';

abstract final class AipDevice {
  static const MethodChannel _channel = MethodChannel('aip/device');

  static Future<String> model() async {
    try {
      final v = await _channel.invokeMethod<String>('model');
      if (v != null && v.trim().isNotEmpty) return v.trim();
    } catch (_) {
      // 取不到机型时用通用名称
    }
    return 'Android';
  }

  static String? _version;

  /// 应用的版本号（如 0.2.0）。取不到时返回空串。
  static Future<String> appVersion() async {
    final cached = _version;
    if (cached != null) return cached;
    try {
      final info = await _channel.invokeMethod<Map<Object?, Object?>>('info');
      final v = info?['version'];
      return _version = v is String ? v.trim() : '';
    } catch (_) {
      return '';
    }
  }
}
