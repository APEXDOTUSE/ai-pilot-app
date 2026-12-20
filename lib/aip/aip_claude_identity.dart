// AI Pilot（0.2.7/0.2.8）：设置里的开关——发往本平台网关（claude-gpt.cc）的 Claude 请求
// 带不带 Claude Code 兼容格式。默认打开；关掉后只影响发往我们网关的请求，别的服务商本来就不带。
//
// 打开时（具体见 aip_claude_mimicry.dart）请求按 Claude Code CLI 的请求格式补充：
//   - 请求头 User-Agent: claude-cli/... 和 x-app: cli；
//   - 请求头 anthropic-beta 含 claude-code-20250219；
//   - 请求体 metadata.user_id（JSON：device_id + session_id）；
//   - 请求体 system 数组首块放计费归因块（x-anthropic-billing-header … cc_entrypoint=cli;）。
// 每次发请求时现读，改完对之后的请求立即生效；开关存在这台手机上，不跟账号走。
//
// device_id：随机生成（64 位十六进制），持久保存在这台手机上，重装/重启后不变。
// session_id：0.2.8 起不再持久化——每个聊天会话（conversation）各自一个随机 UUID，
//   同一会话内保持不变，新建对话换新的，App 重启后重新生成；拿不到会话 id 时按进程一个。
//   这样 sub2api 按 session_id 的粘性路由按对话生效，不会把所有对话粘死在一个账号上。
import 'dart:collection';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 设置里的那个开关。
class AipClaudeIdentity extends ChangeNotifier {
  AipClaudeIdentity._();
  static final AipClaudeIdentity instance = AipClaudeIdentity._();

  static const String _key = 'aip_claude_identity';
  static const String _deviceIdKey = 'aip_claude_identity_device_id';
  // 最多同时记住这么多个会话的 session_id（按最近使用淘汰），免得长跑内存一直涨。
  static const int _maxSessionIds = 512;

  static final Random _random = Random.secure();

  bool _enabled = true;
  Future<void>? _loading;
  String? _deviceId;
  final LinkedHashMap<String, String> _sessionIds =
      LinkedHashMap<String, String>();
  String? _processSessionId;

  /// 发往本平台网关的请求带不带 Claude Code 兼容格式。默认开。
  bool get enabled => _enabled;

  /// 随机生成的设备标识（64 位十六进制），存在这台手机上，重启后不变。
  String get deviceId => _deviceId ??= _persist(_deviceIdKey, _newDeviceId());

  /// 某个聊天会话的 session_id（UUID 格式），只存在内存里。
  /// 同一会话内保持不变；新会话（或 App 重启后）换新的；没有会话 id 时按进程一个。
  String sessionIdFor(String? conversationId) {
    final id = conversationId?.trim() ?? '';
    if (id.isEmpty) {
      return _processSessionId ??= _newSessionId();
    }
    final existing = _sessionIds.remove(id);
    if (existing != null) {
      _sessionIds[id] = existing; // 移到末尾：最近用过
      return existing;
    }
    if (_sessionIds.length >= _maxSessionIds) {
      _sessionIds.remove(_sessionIds.keys.first);
    }
    final created = _newSessionId();
    _sessionIds[id] = created;
    return created;
  }

  /// 启动时读一次；读不到就用默认值。并发调用共用同一次读取，等它完成即可。
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(_key);
      if (saved != null && saved != _enabled) {
        _enabled = saved;
        notifyListeners();
      }
      var device = prefs.getString(_deviceIdKey);
      if (device == null || device.isEmpty) {
        device = _deviceId ?? _newDeviceId();
        await prefs.setString(_deviceIdKey, device);
      }
      _deviceId = device;
    } catch (_) {}
  }

  Future<void> setEnabled(bool value) async {
    if (_enabled == value) return;
    _enabled = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_key, value);
    } catch (_) {}
  }

  /// 仅测试用：回到默认、下次重新读（会话 id 也清掉，相当于重启）。
  @visibleForTesting
  void debugReset() {
    _enabled = true;
    _loading = null;
    _deviceId = null;
    _sessionIds.clear();
    _processSessionId = null;
  }

  /// 请求比 load() 先到时先生成、顺手存下，免得下次又换一个。
  String _persist(String key, String value) {
    try {
      SharedPreferences.getInstance()
          .then((prefs) => prefs.setString(key, value))
          .catchError((_) => false);
    } catch (_) {}
    return value;
  }

  static String _randomHex(int bytes) {
    final buffer = StringBuffer();
    for (var i = 0; i < bytes; i++) {
      buffer.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  static String _newDeviceId() => _randomHex(32);

  static String _newSessionId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String part(int start, int end) => bytes
        .sublist(start, end)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${part(0, 4)}-${part(4, 6)}-${part(6, 8)}-${part(8, 10)}-${part(10, 16)}';
  }
}
