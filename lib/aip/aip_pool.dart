// AI Pilot（0.2.9）：号池额度。GET /aip-report/pool，和桌面版 1.7.2 同一套接口和规则：
//   - 不需要登录，不带设备编号、不带密钥；回应带 ETag，下次带 If-None-Match，没变化回 304；
//   - 两次请求至少隔 30 秒；失败后 60 → 120 → 240……秒退避，最长 30 分钟；429 按 Retry-After（60–3600 秒）等；
//   - 连续 3 次不是合规 JSON、或 401/403/404/405/410/501：6 小时内不再请求；
//   - 返回的每个值逐项校验，坏值丢弃；两条窗口（5 小时 / 每周）都没有的平台不显示。
// 只缓存在内存里（不写设置）：重开 App 后第一次取到之前卡片显示“加载中”。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import 'aip_config.dart';

class AipPoolWindow {
  const AipPoolWindow({required this.remain, this.resetAt});

  /// 剩余百分比（0–100 的整数）。
  final int remain;
  final DateTime? resetAt;
}

class AipPoolPlatform {
  const AipPoolPlatform({
    required this.id,
    required this.name,
    required this.state,
    this.h5,
    this.week,
  });

  final String id;
  final String name;

  /// ok / low / down / unknown
  final String state;
  final AipPoolWindow? h5;
  final AipPoolWindow? week;

  bool get hasData => h5 != null || week != null;
}

class AipPoolData {
  const AipPoolData({
    required this.pools,
    this.updatedAt,
    this.stale = false,
    this.nextS = AipPoolClient.nextDef,
  });

  final DateTime? updatedAt;
  final bool stale;
  final int nextS;
  final List<AipPoolPlatform> pools;
}

/// 给界面的结果：[data] 是上一次成功取到的内容；[okAt] 是最近一次确认数据有效（200 / 304）的时间；
/// [error] 是最近一次失败的原因（成功后清空）；[nextTry] 是最早什么时候会再真的发请求。
class AipPoolResult {
  const AipPoolResult({
    required this.data,
    required this.okAt,
    required this.error,
    required this.nextTry,
    required this.at,
  });

  final AipPoolData? data;
  final DateTime? okAt;
  final String error;
  final DateTime? nextTry;
  final DateTime at;

  bool get ok => data != null;
}

class AipPoolClient {
  AipPoolClient({
    http.Client? client,
    String? origin,
    DateTime Function()? now,
    this.version = '',
  }) : _client = client ?? http.Client(),
       _origin = origin ?? AipConfig.gatewayOrigin,
       _now = now ?? DateTime.now;

  static const Duration minGap = Duration(seconds: 30);
  static const Duration timeout = Duration(seconds: 8);
  static const int nextDef = 180;
  static const int nextMin = 60;
  static const int nextMax = 1800;
  static const int backoffMinSeconds = 60;
  static const int backoffMaxSeconds = 1800;
  static const int badMax = 3;
  static const Duration noApiFor = Duration(hours: 6);
  static const int maxPools = 8;
  static const int maxBodyBytes = 64 * 1024;

  static final AipPoolClient instance = AipPoolClient();

  final http.Client _client;
  final String _origin;
  final DateTime Function() _now;
  final String version;

  AipPoolData? _data;
  String _etag = '';
  DateTime? _okAt;
  DateTime? _tryAt;
  DateTime? _blockedUntil;
  DateTime? _retryAt;
  int _fails = 0;
  int _bad = 0;
  String _error = '';
  Future<void>? _inflight;

  /// 仅测试用：清掉缓存。
  @visibleForTesting
  void reset() {
    _data = null;
    _etag = '';
    _okAt = null;
    _tryAt = null;
    _blockedUntil = null;
    _retryAt = null;
    _fails = 0;
    _bad = 0;
    _error = '';
    _inflight = null;
  }

  AipPoolResult get result {
    final t = _now();
    DateTime? nextTry;
    void later(DateTime? d) {
      if (d == null) return;
      if (nextTry == null || d.isAfter(nextTry!)) nextTry = d;
    }

    if (_tryAt != null) later(_tryAt!.add(minGap));
    later(_retryAt);
    later(_blockedUntil);
    return AipPoolResult(
      data: _data,
      okAt: _okAt,
      error: _error,
      nextTry: nextTry,
      at: t,
    );
  }

  static final RegExp _idRe = RegExp(r'^[a-z0-9_-]{1,24}$');
  static final RegExp _isoRe = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})$',
  );
  static final RegExp _numRe = RegExp(r'^\s*-?\d+(\.\d+)?\s*$');
  static const List<String> _states = ['ok', 'low', 'down', 'unknown'];

  static DateTime? _iso(Object? raw) {
    if (raw is! String || !_isoRe.hasMatch(raw)) return null;
    return DateTime.tryParse(raw)?.toUtc();
  }

  /// 一个窗口：{remain: 0–100 的整数, reset_at: ISO 或 null}；不合规返回 null。
  /// remain 只认数字或数字字符串（null、''、false、[] 不能当 0，否则会被画成 0%）。
  static AipPoolWindow? validWindow(Object? w) {
    if (w is! Map) return null;
    final raw = w['remain'];
    final okNum =
        raw is num || (raw is String && _numRe.hasMatch(raw));
    if (!okNum) return null;
    final r = raw is num ? raw.toDouble() : double.tryParse(raw as String);
    if (r == null || !r.isFinite) return null;
    final remain = r.round().clamp(0, 100);
    return AipPoolWindow(remain: remain, resetAt: _iso(w['reset_at']));
  }

  static AipPoolPlatform? validPool(Object? p) {
    if (p is! Map) return null;
    final id = p['id'];
    if (id is! String || !_idRe.hasMatch(id)) return null;
    var name = p['name'] is String ? (p['name'] as String) : '';
    name = name.replaceAll(RegExp(r'[\u0000-\u001f\u007f]'), '').trim();
    if (name.length > 20) name = name.substring(0, 20);
    final h5 = validWindow(p['h5']);
    final week = validWindow(p['week']);
    if (h5 == null && week == null) return null;
    final state = p['state'] is String && _states.contains(p['state'])
        ? p['state'] as String
        : 'unknown';
    return AipPoolPlatform(
      id: id,
      name: name.isEmpty ? id : name,
      state: state,
      h5: h5,
      week: week,
    );
  }

  /// 整个回应：不合规返回 null。
  static AipPoolData? validBody(Object? j) {
    if (j is! Map || j['ok'] != true) return null;
    final rawPools = j['pools'];
    if (rawPools is! List) return null;
    final seen = <String>{};
    final pools = <AipPoolPlatform>[];
    for (final p in rawPools.take(maxPools * 2)) {
      final v = validPool(p);
      if (v == null || !seen.add(v.id)) continue;
      pools.add(v);
      if (pools.length >= maxPools) break;
    }
    final nsRaw = j['next_s'];
    final ns = nsRaw is int ? nsRaw.clamp(nextMin, nextMax) : nextDef;
    return AipPoolData(
      updatedAt: _iso(j['updated_at']),
      stale: j['stale'] == true,
      nextS: ns,
      pools: pools,
    );
  }

  Uri get _uri => Uri.parse('$_origin/aip-report/pool');

  void _failed(String why) {
    _error = why;
    _fails += 1;
    final seconds = backoffMinSeconds * (1 << (_fails - 1).clamp(0, 10));
    _retryAt = _now().add(
      Duration(seconds: seconds > backoffMaxSeconds ? backoffMaxSeconds : seconds),
    );
  }

  void _succeeded() {
    _okAt = _now();
    _error = '';
    _fails = 0;
    _retryAt = null;
    _bad = 0;
    // 0.2.15：刷新按钮（force）在 429 封锁 / 无接口窗口里也取到了，封锁随之解除
    _blockedUntil = null;
  }

  void _giveUp(String why) {
    _blockedUntil = _now().add(noApiFor);
    _data = null;
    _error = why;
  }

  Future<void> _fetchOnce() async {
    _tryAt = _now();
    final headers = <String, String>{
      'Accept': 'application/json',
      if (version.isNotEmpty) 'X-AIP-Version': version,
      if (_etag.isNotEmpty && _data != null) 'If-None-Match': _etag,
    };
    http.Response res;
    try {
      res = await _client.get(_uri, headers: headers).timeout(timeout);
    } on TimeoutException {
      _failed('timeout');
      return;
    } catch (_) {
      _failed('network');
      return;
    }
    if (res.statusCode == 304 && _data != null) {
      _succeeded();
      return;
    }
    if (res.statusCode == 200) {
      Object? j;
      try {
        j = jsonDecode(utf8.decode(res.bodyBytes, allowMalformed: true));
      } catch (_) {
        j = null;
      }
      final v = validBody(j);
      if (v == null) {
        _bad += 1;
        if (_bad >= badMax) {
          _giveUp('bad_json');
        } else {
          _failed('bad_json');
        }
        return;
      }
      _data = v;
      _succeeded();
      final tag = res.headers['etag'] ?? '';
      _etag = tag.length <= 200 ? tag : '';
      return;
    }
    if (res.statusCode == 429) {
      final ra = int.tryParse(res.headers['retry-after'] ?? '') ?? 60;
      final sec = ra.clamp(60, 3600);
      _blockedUntil = _now().add(Duration(seconds: sec));
      _error = 'http 429';
      return;
    }
    if (const [401, 403, 404, 405, 410, 501].contains(res.statusCode)) {
      _giveUp('http ${res.statusCode}');
      return;
    }
    _failed('http ${res.statusCode}');
  }

  /// 取号池额度。同一时间只发一个请求；离上次请求不到 30 秒、失败后的退避期内、被限流时直接给缓存。
  /// 0.2.15：[force] 为真（卡片上的刷新按钮）时跳过那几道时间检查，立刻去取；同一时间仍然只发一个请求。
  /// 永远不抛错：失败时 [AipPoolResult.ok] 取决于有没有上一次的数据。
  Future<AipPoolResult> get({bool force = false}) async {
    final t = _now();
    if (_inflight != null) {
      await _inflight;
      return result;
    }
    if (!force) {
      if ((_blockedUntil != null && _blockedUntil!.isAfter(t)) ||
          (_retryAt != null && _retryAt!.isAfter(t))) {
        return result;
      }
      if (_tryAt != null &&
          !t.isBefore(_tryAt!) &&
          t.difference(_tryAt!) < minGap) {
        return result;
      }
    }
    final f = _fetchOnce().catchError((Object _) => _failed('error'));
    late final Future<void> running;
    running = f.then((_) {
      if (identical(_inflight, running)) _inflight = null;
    });
    _inflight = running;
    await running;
    return result;
  }
}
