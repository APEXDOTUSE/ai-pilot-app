// 安全存储：续期令牌和 API 密钥只放在这里（Android Keystore 加密），
// 不进数据库、不进普通偏好设置、不进备份。
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

abstract class AipSecureStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);

  /// 清空全部内容（读不出来、解不开时用）。
  Future<void> clear();
}

class FlutterAipSecureStore implements AipSecureStore {
  const FlutterAipSecureStore();

  // 用插件自己的加密方式（AES 密钥由 Android Keystore 保护），不用已被谷歌弃用的
  // EncryptedSharedPreferences；密钥库里的密钥失效、数据解不开时由插件清空重来。
  // 注：插件每次启动会先探测有没有旧格式（EncryptedSharedPreferences）的数据，
  // 探测时日志里会出现一条 “Could not decrypt key” 的报错，那是探测失败后走正常路径，
  // 不是数据损坏。
  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(resetOnError: true),
  );

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);

  @override
  Future<void> clear() => _storage.deleteAll();
}

/// 测试用：只在内存里。
class MemoryAipSecureStore implements AipSecureStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);

  @override
  Future<void> clear() async => values.clear();
}
