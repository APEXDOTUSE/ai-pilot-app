// 手机端上报：启动、心跳、登录 / 退出、错误计数。协议见 docs/mobile-telemetry.md（v0.3）。
//
// 上报什么：随机安装 ID、应用版本、系统版本和机型、登录方式、账号编号、所用密钥的编号和尾号
// （用 API 密钥登录时，启动和心跳上报里带完整密钥，平台比对出账号后只留编号）、所选模型、
// 错误代码的计数、网络类型。
// 不上报：对话内容、提示词、附件、文件名、密码、令牌、邮箱、用户名、位置、任何硬件标识。
//
// 用户可以在“关于”页关掉“发送使用情况”；关掉后只保留更新检查（内容更少，见 _minimalBody）。
// 任何情况下上报都不阻塞界面、不弹提示。这里只解析并保存平台下发的候选版本
// （[AipTelemetry.candidate]）；下载、安装和更新结果在 aip_update.dart。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'aip_config.dart';
import 'aip_diag.dart';
import 'aip_pinned_models.dart';
import 'aip_session.dart';

typedef AipModelRef = ({String provider, String id});

/// 上报要用到的环境信息。真机上的实现在 aip_telemetry_binding.dart，测试里用假的。
abstract class AipTelemetryEnv {
  /// 应用信息：version、version_code、package、abi、installer、first_install_at。
  Future<Map<String, dynamic>> appInfo();

  /// 设备信息：os、os_version、sdk、brand、manufacturer、model、abis、locale、tz。
  Future<Map<String, dynamic>> deviceInfo();

  /// wifi / cellular / ethernet / vpn / other / none。
  Future<String> netType();

  /// 当前选中的聊天模型。
  AipModelRef? currentModel();

  /// 登录会话（只读）。
  AipSession? get session;

  /// 自检包用的是假账号：一律按未登录上报，不把假的账号编号发给平台。
  bool get reportAsLoggedOut => false;
}

abstract class AipTelemetryStore {
  Future<String?> read();
  Future<void> write(String content);
}

class FileAipTelemetryStore implements AipTelemetryStore {
  FileAipTelemetryStore(this.file);
  final File file;

  @override
  Future<String?> read() async =>
      await file.exists() ? await file.readAsString() : null;

  @override
  Future<void> write(String content) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(content, flush: true);
    await tmp.rename(file.path);
  }
}

class MemoryAipTelemetryStore implements AipTelemetryStore {
  String? content;

  @override
  Future<String?> read() async => content;

  @override
  Future<void> write(String content) async => this.content = content;
}

/// 平台下发的候选更新（协议第 8.2 节）。任何一个字段不合规就整个当作没有。
@immutable
class AipUpdateInfo {
  const AipUpdateInfo({
    required this.version,
    required this.versionCode,
    required this.abi,
    required this.size,
    required this.sha256,
    required this.notes,
    required this.mandatory,
    required this.minSdk,
    required this.url,
    this.help,
  });

  final String version;
  final int versionCode;
  final String abi;
  final int size;
  final String sha256;
  final String notes;
  final bool mandatory;
  final int minSdk;

  /// 站内相对路径；下载地址 = 网关地址 + url。
  final String url;

  /// 平台下发的“允许安装未知应用”补充说明（可选，协议 8.6）。
  final String? help;

  /// 是不是同一个安装包（版本号和校验值都相同）。
  bool samePackage(AipUpdateInfo? other) =>
      other != null &&
      other.versionCode == versionCode &&
      other.sha256 == sha256 &&
      other.abi == abi;

  static final RegExp _ver = RegExp(r'^\d{1,4}\.\d{1,4}\.\d{1,6}$');
  static final RegExp _sha = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _url = RegExp(
    r'^/aip-report/mobile/pkg/(\d{1,9})/AI-Pilot-(arm64-v8a|universal)\.apk$',
  );

  static AipUpdateInfo? tryParse(
    Object? raw, {
    required int currentVersionCode,
    required int deviceSdk,
  }) {
    if (raw is! Map) return null;
    final version = raw['version'];
    final code = raw['version_code'];
    final abi = raw['abi'];
    final size = raw['size'];
    final sha = raw['sha256'];
    final notes = raw['notes'] ?? '';
    final mandatory = raw['mandatory'];
    final minSdk = raw['min_sdk'] ?? 0;
    final url = raw['url'];
    if (version is! String || !_ver.hasMatch(version)) return null;
    if (code is! int || code <= currentVersionCode) return null;
    if (abi != 'arm64-v8a' && abi != 'universal') return null;
    if (size is! int || size < 5242880 || size > 314572800) return null;
    if (sha is! String || !_sha.hasMatch(sha)) return null;
    if (notes is! String) return null;
    if (mandatory is! bool) return null;
    if (minSdk is! int || (deviceSdk > 0 && minSdk > deviceSdk)) return null;
    if (url is! String) return null;
    final m = _url.firstMatch(url);
    if (m == null || m.group(1) != '$code' || m.group(2) != abi) return null;
    final help = raw['help'];
    return AipUpdateInfo(
      version: version,
      versionCode: code,
      abi: abi as String,
      size: size,
      sha256: sha,
      notes: notes.length > 2000 ? notes.substring(0, 2000) : notes,
      mandatory: mandatory,
      minSdk: minSdk,
      url: url,
      help: help is String && help.trim().isNotEmpty
          ? (help.length > 500 ? help.substring(0, 500) : help)
          : null,
    );
  }
}

enum _Outcome { ok, dropped, transient, disabled }

class AipTelemetry extends ChangeNotifier {
  AipTelemetry({
    required this._env,
    required this._store,
    http.Client? client,
    DateTime Function()? now,
    this.origin = AipConfig.gatewayOrigin,
    this.timeout = const Duration(seconds: 8),
  }) : _client = client ?? http.Client(),
       _now = now ?? DateTime.now;

  /// 真机上由 AipTelemetryBinding.start 装好；测试和桌面为空。
  static AipTelemetry? instance;

  static const String path = '/aip-report/mobile/ping';
  static const int maxBodyBytes = 16384;
  static const Set<String> _urgentCodes = {
    'NO_SESSION',
    'BAD_KEY',
    'STARTUP',
    'CRASH',
    // 0.2.9：连续没数据超时、上游 200 但空回复——尽快上报，便于从平台看到“没响应”
    'TIMEOUT',
    'EMPTY',
  };

  final AipTelemetryEnv _env;
  final AipTelemetryStore _store;
  final http.Client _client;
  final DateTime Function() _now;
  final String origin;
  final Duration timeout;

  // ---- 持久化的状态 ----
  String installId = '';
  bool _userEnabled = true;
  String _since = '';
  int _total = 0;
  final Map<String, int> _byCode = <String, int>{};
  final List<Map<String, dynamic>> _recent = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> _queue = <Map<String, dynamic>>[];
  int _lastOkMs = 0;
  int _lastCheckMs = 0;
  // 最近一次“检查更新”（手动或自动精简 check）的真实结果和失败原因，只放在内存里。
  bool _lastCheckOk = false;
  String? _lastCheckError;
  int _failCount = 0;
  int _nextAtMs = 0;
  int _disabledUntilMs = 0;
  int _platformOffUntilMs = 0;
  int _nextPingS = 86400;
  bool _running = false;
  Map<String, dynamic>? _updateRaw;
  List<String>? _platformPinned;

  // ---- 只在内存里 ----
  Map<String, dynamic> _app = const <String, dynamic>{};
  Map<String, dynamic> _device = const <String, dynamic>{};
  String _net = 'other';
  int _lastAutoMs = 0;
  bool _omitRecentOnce = false;
  final Map<String, int> _triggeredAt = <String, int>{};
  final Map<String, List<int>> _codeTimes = <String, List<int>>{};
  Future<void> _chain = Future<void>.value();

  /// 上次是否正常退出：ok / crash / unknown。
  String prevExit = 'unknown';

  /// 最近一次因为请求不合规（HTTP 400）被丢弃的上报，给排查用（不含正文）。
  String? lastDropped;

  /// 平台下发的候选更新；没有或不合规时为空。
  AipUpdateInfo? candidate;

  /// 平台每答复一次“有没有更新”（200 且带 update 字段；更新结果上报的答复不算）就加一。
  /// 更新模块用它判断“已经又检查过一次”（协议 8.3 第 6 条）。
  int updateSeq = 0;

  /// 当前安装的 versionCode；取不到为 0。
  int get currentVersionCode =>
      _app['version_code'] is int ? _app['version_code'] as int : 0;

  /// 品牌和厂商（小写），只用来选“允许安装未知应用”的说明文字。
  String get deviceBrand =>
      '${_device['manufacturer'] ?? ''} ${_device['brand'] ?? ''}'
          .toLowerCase();

  /// 现在用的是哪种网络：wifi / cellular / ethernet / vpn / other / none。
  Future<String> netTypeNow() async {
    await _refreshNet();
    return _net;
  }

  /// 最近一次检查更新失败的原因（给人看的短句）；最近一次成功时为空。
  String? get lastCheckError => _lastCheckError;

  /// 最近一次上报成功的时间；从没成功过为空。
  DateTime? get lastOkAt =>
      _lastOkMs > 0 ? DateTime.fromMillisecondsSinceEpoch(_lastOkMs) : null;

  /// “发送使用情况”开关（默认开）。
  bool get userEnabled => _userEnabled;

  int get _ms => _now().millisecondsSinceEpoch;

  /// 带毫秒的 UTC 时间。生成一次后原样保存，重发时一字不变（平台用它去重）。
  static String iso(DateTime t) => DateTime.fromMillisecondsSinceEpoch(
    t.millisecondsSinceEpoch,
    isUtc: true,
  ).toIso8601String();

  // ---------- 初始化与保存 ----------

  Future<void> init() async {
    Map<String, dynamic>? j;
    try {
      final raw = await _store.read();
      if (raw != null && raw.isNotEmpty) {
        j = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      }
    } catch (_) {
      j = null;
    }
    final id = j?['install_id'];
    installId =
        id is String && RegExp(r'^[A-Za-z0-9._:{}-]{4,80}$').hasMatch(id)
        ? id
        : _uuid4();
    _userEnabled = j?['user_enabled'] != false;
    final e = j?['errors'];
    if (e is Map) {
      _since = e['since'] is String ? e['since'] as String : '';
      _total = e['total'] is int ? e['total'] as int : 0;
      if (e['by_code'] is Map) {
        (e['by_code'] as Map).forEach((k, v) {
          if (k is String && v is int) _byCode[k] = v;
        });
      }
      if (e['recent'] is List) {
        for (final r in e['recent'] as List) {
          if (r is Map) _recent.add(Map<String, dynamic>.from(r));
        }
      }
    }
    if (_since.isEmpty) _since = iso(_now());
    if (j?['queue'] is List) {
      for (final q in j!['queue'] as List) {
        if (q is Map) _queue.add(Map<String, dynamic>.from(q));
      }
    }
    int n(String k) => j?[k] is int ? j![k] as int : 0;
    _lastOkMs = n('last_ok_ms');
    _lastCheckMs = n('last_check_ms');
    _failCount = n('fail_count');
    _nextAtMs = n('next_at_ms');
    _disabledUntilMs = n('disabled_until_ms');
    _platformOffUntilMs = n('platform_off_until_ms');
    _nextPingS = (n('next_ping_s') == 0 ? 86400 : n('next_ping_s')).clamp(
      3600,
      604800,
    );
    prevExit = j == null ? 'unknown' : (j['running'] == true ? 'crash' : 'ok');
    _running = true;

    try {
      _app = await _env.appInfo();
      _device = _trimDevice(await _env.deviceInfo());
    } catch (_) {}
    await _refreshNet();

    if (j?['update'] is Map) {
      _updateRaw = Map<String, dynamic>.from(j!['update'] as Map);
      candidate = _parseUpdate(_updateRaw);
      if (candidate == null) _updateRaw = null;
    }
    _platformPinned = AipPinnedModels.parsePlatformList(j?['pinned_models']);
    AipPinnedModels.platformPinned = _platformPinned;
    _pruneQueue();
    // 上次没有正常退出：记一条，随这次启动的上报带上
    if (prevExit == 'crash') _count('CRASH', 'startup');
    await _save();
  }

  Future<void> _save() async {
    try {
      await _store.write(
        jsonEncode({
          'v': 1,
          'install_id': installId,
          'user_enabled': _userEnabled,
          'errors': _errorsSnapshot(),
          'queue': _queue,
          'last_ok_ms': _lastOkMs,
          'last_check_ms': _lastCheckMs,
          'fail_count': _failCount,
          'next_at_ms': _nextAtMs,
          'disabled_until_ms': _disabledUntilMs,
          'platform_off_until_ms': _platformOffUntilMs,
          'next_ping_s': _nextPingS,
          'running': _running,
          'update': _updateRaw,
          'pinned_models': _platformPinned,
        }),
      );
    } catch (_) {
      // 存不下来就算了，不影响使用
    }
  }

  static String _uuid4() {
    final r = Random.secure();
    final b = List<int>.generate(16, (_) => r.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
        '${h.substring(16, 20)}-${h.substring(20)}';
  }

  static String _cut(Object? v, int max) {
    final s = (v ?? '').toString();
    return s.length > max ? s.substring(0, max) : s;
  }

  Map<String, dynamic> _trimDevice(Map<String, dynamic> d) {
    final out = Map<String, dynamic>.from(d);
    for (final k in const ['brand', 'manufacturer', 'model']) {
      if (out[k] != null) out[k] = _cut(out[k], 60);
    }
    if (out['abis'] is List) {
      out['abis'] = (out['abis'] as List).take(4).map((e) => '$e').toList();
    }
    return out;
  }

  Future<void> _refreshNet() async {
    try {
      _net = await _env.netType();
    } catch (_) {}
  }

  // ---------- 组包 ----------

  Map<String, dynamic> _account() {
    final s = _env.session;
    if (s == null || !s.isLoggedIn || _env.reportAsLoggedOut) {
      return {'login': 'none', 'user_id': null};
    }
    if (s.keyMode) return {'login': 'key', 'user_id': null};
    final id = s.user?.id ?? 0;
    return {'login': 'account', 'user_id': id > 0 ? id : null};
  }

  /// [withKey]：只有用 API 密钥登录、且是启动或心跳上报时才带完整密钥。
  Map<String, dynamic> _keys({required bool withKey}) {
    final s = _env.session;
    final out = <String, dynamic>{'claude': null, 'gpt': null, 'grok': null};
    if (s == null || !s.isLoggedIn || _env.reportAsLoggedOut) return out;
    for (final app in AipApp.values) {
      final key = s.keyFor(app);
      if (key.isEmpty) continue;
      final tail = key.length >= 4 ? key.substring(key.length - 4) : key;
      out[app.name] = s.keyMode
          // 密钥登录：不带 id（拿不到；平台只信比对结果）
          ? {'tail': tail, if (withKey) 'key': key}
          : {'id': s.data?.keyIds[app], 'tail': tail};
    }
    return out;
  }

  static final RegExp _looksLikeKey = RegExp(r'^sk-[A-Za-z0-9_-]{20,}');

  /// 模型名形如密钥的不报（平台也会丢掉这个字段）。
  static String? safeModelId(String? id) {
    final v = (id ?? '').trim();
    if (v.isEmpty || _looksLikeKey.hasMatch(v)) return null;
    return v.length > 80 ? v.substring(0, 80) : v;
  }

  Map<String, dynamic>? _model() {
    try {
      final m = _env.currentModel();
      if (m == null) return null;
      final id = safeModelId(m.id);
      if (id == null || !AipConfig.isOurProvider(m.provider)) return null;
      return {'provider': m.provider, 'id': id};
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> _body(
    String event,
    Map<String, dynamic> extra, {
    bool withKey = false,
    Map<String, dynamic>? account,
    Map<String, dynamic>? keys,
  }) => {
    'v': 1,
    'event': event,
    'at': iso(_now()),
    'install_id': installId,
    'app': _app,
    'device': _device,
    'account': account ?? _account(),
    'keys': keys ?? _keys(withKey: withKey),
    'model': _model(),
    'net': {'type': _net},
    'extra': extra,
  };

  /// 用户关了“发送使用情况”时的更新检查：只带版本和系统信息。
  Map<String, dynamic> _minimalBody() => {
    'v': 1,
    'event': 'check',
    'at': iso(_now()),
    'install_id': installId,
    'app': _app,
    'device': {'sdk': _device['sdk'], 'abis': _device['abis']},
    '_minimal': true,
  };

  // ---------- 错误计数 ----------

  Map<String, dynamic> _errorsSnapshot({bool omitRecent = false}) => {
    'since': _since,
    'total': _total,
    'by_code': Map<String, int>.from(_byCode),
    'recent': omitRecent
        ? <Map<String, dynamic>>[]
        : _recent.map(Map<String, dynamic>.from).toList(),
  };

  void _count(String code, String where, {int? http, String? model}) {
    _total++;
    final key = _byCode.containsKey(code) || _byCode.length < 20
        ? code
        : 'OTHER';
    _byCode[key] = (_byCode[key] ?? 0) + 1;
    _recent.add({
      'at': iso(_now()),
      'code': code,
      'where': where,
      if (http != null) 'http': http,
      if (where == 'chat' && safeModelId(model) != null)
        'model': safeModelId(model),
    });
    while (_recent.length > 10) {
      _recent.removeAt(0);
    }
  }

  /// 记一次错误。只记代码，不记原文。
  void recordError(String code, String where, {int? http, String? model}) {
    final c = code.toUpperCase().replaceAll(RegExp('[^A-Z0-9_]'), '_');
    if (c.isEmpty) return;
    final safe = c.length > 30 ? c.substring(0, 30) : c;
    _count(
      safe,
      where,
      http: http,
      model: model ?? (where == 'chat' ? '${_model()?['id'] ?? ''}' : null),
    );
    unawaited(_save());
    // 要紧的错误，或同一种 10 分钟内出现 3 次：尽快上报一次（同一种 10 分钟内只触发一次）
    final now = _ms;
    final times = _codeTimes.putIfAbsent(safe, () => <int>[])
      ..add(now)
      ..removeWhere((t) => now - t > 600000);
    final urgent = _urgentCodes.contains(safe) || times.length >= 3;
    if (urgent && now - (_triggeredAt[safe] ?? -600000) >= 600000) {
      _triggeredAt[safe] = now;
      unawaited(_auto('error', const <String, dynamic>{}));
    }
  }

  /// 带着错误计数的上报收到 200 之后：减掉已经报上去的那部分，换一个新的 since。
  void _clearErrors(Map<String, dynamic> sent) {
    _total = max(0, _total - (sent['total'] as int));
    (sent['by_code'] as Map).forEach((k, v) {
      final left = (_byCode[k] ?? 0) - (v as int);
      if (left > 0) {
        _byCode[k as String] = left;
      } else {
        _byCode.remove(k);
      }
    });
    final sentRecent = sent['recent'] as List;
    if (sentRecent.isEmpty) {
      // 这次没带明细（正文太大）：明细跟着计数一起清掉
      if (_total == 0) _recent.clear();
    } else {
      final lastAt = (sentRecent.last as Map)['at'] as String;
      _recent.removeWhere((r) => (r['at'] as String).compareTo(lastAt) <= 0);
    }
    _since = iso(_now());
  }

  // ---------- 发送 ----------

  Future<T> _serial<T>(Future<T> Function() job) {
    final r = _chain.then((_) => job());
    _chain = r.then<void>((_) {}, onError: (_) {});
    return r;
  }

  bool get _platformOff => _ms < _platformOffUntilMs;

  void _fail() {
    _failCount++;
    final minutes = _failCount == 1 ? 5 : (_failCount == 2 ? 10 : 30);
    _nextAtMs = _ms + minutes * 60000;
  }

  AipUpdateInfo? _parseUpdate(Object? raw) => AipUpdateInfo.tryParse(
    raw,
    currentVersionCode: _app['version_code'] is int
        ? _app['version_code'] as int
        : 0,
    deviceSdk: _device['sdk'] is int ? _device['sdk'] as int : 0,
  );

  Future<_Outcome> _deliver(Map<String, dynamic> body) async {
    final minimal = body['_minimal'] == true;
    final payload = Map<String, dynamic>.from(body)..remove('_minimal');
    Map<String, dynamic>? sentErrors;
    if (!minimal) {
      sentErrors = _errorsSnapshot(omitRecent: _omitRecentOnce);
      payload['errors'] = sentErrors;
    }
    var text = jsonEncode(payload);
    if (sentErrors != null && utf8.encode(text).length > maxBodyBytes) {
      sentErrors['recent'] = <Map<String, dynamic>>[];
      text = jsonEncode(payload);
    }
    http.Response res;
    try {
      res = await _client
          .post(
            Uri.parse('$origin$path'),
            headers: {
              'Content-Type': 'application/json; charset=utf-8',
              'X-AIP-Platform': 'android',
              'X-AIP-Version': '${_app['version'] ?? ''}',
              'X-AIP-Brand': 'claude-gpt',
            },
            body: text,
          )
          .timeout(timeout);
    } catch (_) {
      _fail();
      await _save();
      return _Outcome.transient;
    }
    final status = res.statusCode;
    aipDiag('telemetry<', {
      'event': payload['event'],
      'status': status,
      'bytes': res.bodyBytes.length,
      'sent': utf8.encode(text).length,
    });
    if (status == 200) {
      Object? j;
      try {
        j = jsonDecode(utf8.decode(res.bodyBytes));
      } catch (_) {}
      if (j is! Map || j['ok'] != true) {
        _fail();
        await _save();
        return _Outcome.transient;
      }
      _failCount = 0;
      _nextAtMs = 0;
      _lastOkMs = _ms;
      _omitRecentOnce = false;
      if (sentErrors != null) _clearErrors(sentErrors);
      final next = j['next_ping_s'];
      _nextPingS = (next is int ? next : 86400).clamp(3600, 604800);
      // 平台侧的总开关：关掉时安静 7 天（更新检查除外）
      _platformOffUntilMs = j['enabled'] == false ? _ms + 7 * 86400000 : 0;
      // 可选：平台下发的主力模型名单（models.pinned）。没有这个字段就保持现状。
      final models = j['models'];
      if (models is Map && models.containsKey('pinned')) {
        _platformPinned = AipPinnedModels.parsePlatformList(models['pinned']);
        AipPinnedModels.platformPinned = _platformPinned;
      }
      if (j.containsKey('update')) {
        // 更新结果上报（event: update）的答复不算“又检查了一次”：否则报完失败马上就会重试
        if (payload['event'] != 'update') updateSeq++;
        final parsed = _parseUpdate(j['update']);
        candidate = parsed;
        _updateRaw = parsed == null
            ? null
            : Map<String, dynamic>.from(j['update'] as Map);
      }
      await _save();
      notifyListeners();
      return _Outcome.ok;
    }
    if (status == 404 || status == 405 || status == 410 || status == 501) {
      // 平台还没有这个接口：6 小时内不再发
      _disabledUntilMs = _ms + 6 * 3600000;
      _queue.clear();
      await _save();
      return _Outcome.disabled;
    }
    if (status == 429) {
      var wait = 600;
      final header = int.tryParse(res.headers['retry-after'] ?? '');
      if (header != null && header > wait) wait = header;
      try {
        final j = jsonDecode(utf8.decode(res.bodyBytes));
        final v = j is Map ? j['retry_after_s'] : null;
        if (v is int && v > wait) wait = v;
      } catch (_) {}
      _nextAtMs = _ms + wait * 1000;
      await _save();
      return _Outcome.transient;
    }
    if (status == 413) {
      _omitRecentOnce = true;
      _nextAtMs = _ms + 5 * 60000;
      await _save();
      return _Outcome.transient;
    }
    if (status == 400) {
      // 请求不合规：重发也一样，丢掉这一条，只记一行（不含正文）
      lastDropped = '${payload['event']} ${payload['at']} HTTP 400';
      debugPrint('[AipTelemetry] dropped $lastDropped');
      return _Outcome.dropped;
    }
    _fail();
    await _save();
    return _Outcome.transient;
  }

  void _pruneQueue() {
    final now = _ms;
    _queue.removeWhere((q) {
      final at = DateTime.tryParse('${q['at']}');
      return at == null || now - at.millisecondsSinceEpoch > 7 * 86400000;
    });
    while (_queue.length > 20) {
      _queue.removeAt(0);
    }
  }

  /// 补发待发队列。返回 false 表示这次发不出去（后面的也先不发）。
  Future<bool> _flushQueue() async {
    _pruneQueue();
    while (_queue.isNotEmpty) {
      final item = _queue.first;
      final at = DateTime.tryParse('${item['at']}');
      final stale = at != null && _ms - at.millisecondsSinceEpoch > 60000;
      final body = Map<String, dynamic>.from(item);
      if (stale) {
        body['extra'] = {
          ...Map<String, dynamic>.from(item['extra'] as Map? ?? const {}),
          'queued': true,
        };
      }
      final r = await _deliver(body);
      if (r == _Outcome.disabled) return false;
      if (r == _Outcome.transient) return false;
      _queue.remove(item);
      await _save();
    }
    return true;
  }

  /// 自动触发的上报（启动、心跳、出错）：发不出去就算了，下一次带着最新状态。
  Future<void> _auto(
    String event,
    Map<String, dynamic> extra, {
    bool bypassInterval = false,
  }) => _serial(() async {
    final now = _ms;
    if (!_userEnabled) {
      // 关了“发送使用情况”：只做更新检查，每个心跳周期最多一次
      if (event != 'error' && now - _lastCheckMs >= _nextPingS * 1000) {
        _lastCheckMs = now;
        if (now >= _disabledUntilMs && now >= _nextAtMs) {
          _noteCheck(await _deliver(_minimalBody()));
        }
        await _save();
      }
      return;
    }
    if (_platformOff || now < _disabledUntilMs || now < _nextAtMs) return;
    if (!bypassInterval && now - _lastAutoMs < 60000) return;
    _lastAutoMs = now;
    await _refreshNet();
    if (!await _flushQueue()) return;
    await _deliver(
      _body(event, extra, withKey: event == 'start' || event == 'heartbeat'),
    );
  });

  /// 一次性的事件（登录、退出）：先存进待发队列再发，保证不丢。
  Future<void> _oneOff(Map<String, dynamic> body) async {
    if (!_userEnabled || _platformOff || _ms < _disabledUntilMs) return;
    _queue.add(body);
    _pruneQueue();
    await _save();
    await _serial(() async {
      if (_ms < _nextAtMs) return;
      await _refreshNet();
      await _flushQueue();
    });
  }

  // ---------- 对外的入口 ----------

  /// 冷启动后调用一次。
  Future<void> reportStart() =>
      _auto('start', {'trigger': 'cold', 'prev_exit': prevExit});

  /// 应用回到前台：距离上次成功上报超过一个心跳周期就发心跳。
  Future<void> onResumed() async {
    if (!_running) {
      _running = true;
      unawaited(_save());
    }
    final since = _userEnabled ? _lastOkMs : _lastCheckMs;
    if (_ms - since >= _nextPingS * 1000) {
      await _auto('heartbeat', {'trigger': 'resume'});
    }
  }

  /// 应用切到后台：记下“正常离开”，下次启动据此判断上次是不是闪退。
  Future<void> onPaused() async {
    if (!_running) return;
    _running = false;
    await _save();
  }

  /// 登录成功后调用。[newKeys]：这次登录新建了几把专用密钥。
  Future<void> reportLogin({required bool keyMode, int newKeys = 0}) async {
    await _oneOff(
      _body('login', {
        'mode': keyMode ? 'key' : 'account',
        'new_keys': newKeys,
      }),
    );
    // 用 API 密钥登录：马上补一次心跳（带完整密钥），让平台尽快对上账号
    if (keyMode) {
      await _auto('heartbeat', {'trigger': 'login'}, bypassInterval: true);
    }
  }

  /// 退出登录时、清凭证之前调用。账号和密钥信息在这里立刻取好。
  Future<void> reportLogout() async {
    final body = _body('logout', const <String, dynamic>{});
    _running = false;
    await _oneOff(body);
    await _save();
  }

  /// 更新过程里的一步（协议第 10 节）：先存进待发队列再发，保证不丢。
  /// 用户关了“发送使用情况”时不发（那时只保留检查更新本身）。
  Future<void> reportUpdate(String step, Map<String, dynamic> extra) =>
      _oneOff(_body('update', {'step': step, ...extra}));

  /// 用户点“检查更新”。返回这次有没有问到平台。
  Future<bool> check() => _serial(() async {
    final now = _ms;
    // 协议要求 check 至少间隔 10 秒。窗口内不再发请求，但返回上一次检查的真实结果：
    // 以前这里直接返回 true，上一次失败（或刚重启）时也会显示“已是最新版本”。
    if (now - _lastCheckMs < 10000) return _lastCheckOk;
    _lastCheckMs = now;
    await _refreshNet();
    final full = _userEnabled && !_platformOff;
    final r = await _deliver(
      full ? _body('check', const <String, dynamic>{}) : _minimalBody(),
    );
    _noteCheck(r);
    await _save();
    return r == _Outcome.ok;
  });

  /// 记下这次检查更新的结果和失败原因（不持久化）。
  void _noteCheck(_Outcome r) {
    _lastCheckOk = r == _Outcome.ok;
    _lastCheckError = switch (r) {
      _Outcome.ok => null,
      _ when _net == 'none' => '没有网络连接',
      _Outcome.disabled => '平台暂不支持检查更新',
      _Outcome.dropped => '请求被平台拒绝',
      _ => '网络或服务器暂时不可用',
    };
  }

  Future<void> setUserEnabled(bool value) async {
    if (_userEnabled == value) return;
    _userEnabled = value;
    if (!value) _queue.clear();
    await _save();
    notifyListeners();
  }

  /// 等正在进行的上报结束（测试用）。
  @visibleForTesting
  Future<void> idle() => _chain;
}
