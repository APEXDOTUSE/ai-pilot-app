// 登录会话：两种登录方式（平台账号 / API 密钥）、令牌续期、
// 为这台手机取或新建专用密钥。逻辑照桌面端 api.js 和 setup.js 的密钥部分。
//
// 保存的东西只有一份 JSON，放在安全存储里：续期令牌、各服务商的密钥、账号的邮箱和编号。
// 密码从不保存，访问令牌只在内存里。
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';

import 'aip_config.dart';
import 'aip_diag.dart';
import 'aip_error_sink.dart';
import 'aip_provider_sync.dart';
import 'aip_secure_store.dart';
import 'gateway_api.dart';

enum AipLoginMode { account, key }

/// 三个固定服务商各自用的密钥。0.2.12 起加了第三个：Grok。
enum AipApp { claude, gpt, grok }

extension AipAppInfo on AipApp {
  String get providerKey => switch (this) {
    AipApp.claude => AipConfig.claudeProviderKey,
    AipApp.gpt => AipConfig.gptProviderKey,
    AipApp.grok => AipConfig.grokProviderKey,
  };

  /// 密钥名称里的应用名。
  String get label => switch (this) {
    AipApp.claude => 'Claude',
    AipApp.gpt => 'GPT',
    AipApp.grok => 'Grok',
  };
}

/// 服务商键名（'Claude' / 'GPT' / 'Grok'）对应的应用；不是我们的服务商返回 null。
AipApp? aipAppForProviderKey(String providerKey) {
  for (final app in AipApp.values) {
    if (app.providerKey == providerKey) return app;
  }
  return null;
}

/// 模型 ID 去掉可能带的服务商前缀（anthropic/claude-… → claude-…）。
String _modelIdTail(String id) {
  final t = id.trim().toLowerCase();
  final slash = t.lastIndexOf('/');
  return slash >= 0 ? t.substring(slash + 1) : t;
}

/// 模型 ID 属于哪个服务商。Claude 走 Anthropic 原生格式，GPT 和 Grok 都走 OpenAI 兼容格式。
bool isClaudeModelId(String id) => _modelIdTail(id).startsWith('claude-');
bool isGptModelId(String id) =>
    RegExp(r'^(gpt-|o\d|codex|chatgpt)', caseSensitive: false).hasMatch(_modelIdTail(id));
bool isGrokModelId(String id) =>
    RegExp(r'^grok(?:$|[-_.])').hasMatch(_modelIdTail(id));

/// 不是聊天用的模型（向量、语音、审核），不放进模型清单。
bool isNonChatModelId(String id) => RegExp(
  r'embedding|whisper|tts|moderation|rerank',
  caseSensitive: false,
).hasMatch(id);

class AipSessionData {
  AipSessionData({
    required this.mode,
    this.user,
    this.refreshToken = '',
    Map<AipApp, String>? keys,
    Map<AipApp, int>? keyIds,
    Map<AipApp, int>? groupIds,
  }) : keys = keys ?? <AipApp, String>{},
       keyIds = keyIds ?? <AipApp, int>{},
       groupIds = groupIds ?? <AipApp, int>{};

  final AipLoginMode mode;
  GatewayUser? user;
  String refreshToken;
  final Map<AipApp, String> keys;
  final Map<AipApp, int> keyIds;

  /// 用户自己选的分组（0.2.6 起）；没选过的不在表里，按默认规则选。
  final Map<AipApp, int> groupIds;

  Map<String, dynamic> toJson() => {
    'v': 1,
    'mode': mode.name,
    if (user != null) 'user': user!.toJson(),
    'refresh': refreshToken,
    'keys': {for (final e in keys.entries) e.key.name: e.value},
    'keyIds': {for (final e in keyIds.entries) e.key.name: e.value},
    'groupIds': {for (final e in groupIds.entries) e.key.name: e.value},
  };

  static AipSessionData? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final mode = AipLoginMode.values.where((m) => m.name == raw['mode']);
    if (mode.isEmpty) return null;
    final keys = <AipApp, String>{};
    final keyIds = <AipApp, int>{};
    final groupIds = <AipApp, int>{};
    for (final app in AipApp.values) {
      final k = raw['keys'] is Map ? (raw['keys'] as Map)[app.name] : null;
      if (k is String && k.isNotEmpty) keys[app] = k;
      final id = raw['keyIds'] is Map ? (raw['keyIds'] as Map)[app.name] : null;
      if (id is num) keyIds[app] = id.toInt();
      final gid =
          raw['groupIds'] is Map ? (raw['groupIds'] as Map)[app.name] : null;
      if (gid is num) groupIds[app] = gid.toInt();
    }
    return AipSessionData(
      mode: mode.first,
      user: raw['user'] is Map
          ? GatewayUser.fromJson(Map<String, dynamic>.from(raw['user'] as Map))
          : null,
      refreshToken: (raw['refresh'] ?? '').toString(),
      keys: keys,
      keyIds: keyIds,
      groupIds: groupIds,
    );
  }
}

/// 专用密钥的名称：AI Pilot · 手机 · <应用> · <机型>。
/// 机型里平台不宜保存的字符去掉（控制字符、& < > ' " \ 和用作分隔的“·”），
/// 整个名称不超过 [AipConfig.keyNameMaxBytes] 字节，超出时截断机型。
String buildPhoneKeyName(AipApp app, String deviceModel) {
  final head =
      '${AipConfig.keyNamePrefix} · ${AipConfig.keyNameDevice} · ${app.label} · ';
  var model = deviceModel
      .replaceAll(RegExp('[\u0000-\u001f\u007f-\u009f&<>\'"\\\\·]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  while (model.isNotEmpty &&
      utf8.encode(head + model).length > AipConfig.keyNameMaxBytes) {
    final runes = model.runes.toList()..removeLast();
    model = String.fromCharCodes(runes).trim();
  }
  return head + (model.isEmpty ? 'Android' : model);
}

/// 这个应用能用的分组：
/// Claude 用 Anthropic 分组（0.2.9 起包含带 claude_code_only 标记的分组——
/// 界面上会标注需开启“Claude Code 模拟”）；GPT 用 OpenAI 分组；Grok 用 Grok 分组（platform = grok）。
/// 没有对应分组时互不借用：那样只会在“GPT”下面再列一遍 Claude 模型。
List<GatewayGroup> eligibleGroups(List<GatewayGroup> groups, AipApp app) => [
  for (final g in groups)
    if (g.active && _groupPlatformMatches(g, app)) g,
];

/// 分组平台的归属规则（只在这里改）。
bool _groupPlatformMatches(GatewayGroup g, AipApp app) {
  final platform = g.platform.toLowerCase();
  return switch (app) {
    AipApp.claude => platform == 'anthropic',
    AipApp.gpt => platform == 'openai',
    AipApp.grok => platform == 'grok',
  };
}

/// 可用分组多于一个时：按名称猜（Claude / GPT / Grok），猜不到用第一个。
/// Claude 优先选不带 claude_code_only 标记的分组（关掉“Claude Code 模拟”时也能用）；
/// 只有这类分组时照常按名称选。
GatewayGroup? pickGroup(List<GatewayGroup> groups, AipApp app) {
  final gs = eligibleGroups(groups, app);
  if (gs.isEmpty) return null;
  if (gs.length == 1) return gs.first;
  final hint = switch (app) {
    AipApp.claude => RegExp('claude', caseSensitive: false),
    AipApp.gpt => RegExp('gpt|openai|codex', caseSensitive: false),
    AipApp.grok => RegExp('grok|xai', caseSensitive: false),
  };
  final plain = app == AipApp.claude
      ? gs.where((g) => !g.claudeCodeOnly).toList()
      : gs;
  final pool = plain.isEmpty ? gs : plain;
  return pool.where((g) => hint.hasMatch(g.name)).firstOrNull ?? pool.first;
}

/// 设置页“分组”一块要显示的内容：这个应用能选的分组，和当前所在的分组。
class AipGroupView {
  const AipGroupView({required this.options, this.currentId});

  final List<GatewayGroup> options;
  final int? currentId;

  GatewayGroup? get current {
    for (final g in options) {
      if (g.id == currentId) return g;
    }
    return null;
  }
}

class AipSession extends ChangeNotifier {
  AipSession({
    this._store = const FlutterAipSecureStore(),
    GatewayApi? api,
    Future<String> Function()? deviceModel,
    DateTime Function()? now,
  }) : api = api ?? GatewayApi(),
       _deviceModel = deviceModel ?? (() async => 'Android'),
       _now = now ?? DateTime.now;

  /// 整个 App 共用的一份（main.dart 启动时装好）。
  static AipSession instance = AipSession();

  static const String storageKey = 'aip_session_v1';

  final AipSecureStore _store;
  final GatewayApi api;
  final Future<String> Function() _deviceModel;
  final DateTime Function() _now;

  AipSessionData? _data;
  String _accessToken = '';
  DateTime _accessExpiresAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 最近一次准备专用密钥时新建了几把（0 表示全部复用）。
  int lastNewKeys = 0;

  /// 续期失败、登录失效时平台给的原因（TOKEN_REVOKED 等）。非空表示要重新登录。
  String? _lostReason;

  /// 0.2.15：登录失效的序号。每次失效、以及失效后又有请求失败都 +1；
  /// 界面（登录失效提示）据此在用户点“稍后”之后的下一次失败再提示。只增不减。
  int _lostSeq = 0;

  AipSessionData? get data => _data;
  AipLoginMode? get mode => _data?.mode;
  bool get keyMode => _data?.mode == AipLoginMode.key;
  GatewayUser? get user => _data?.user;
  String keyFor(AipApp app) => _data?.keys[app] ?? '';

  /// 登录失效（需要重新登录）。界面据此弹提示。
  bool get sessionLost => _lostReason != null;
  String get sessionLostText => expiredText(_lostReason ?? '');

  /// 0.2.15：登录失效的序号（见 [_lostSeq]）。
  int get sessionLostSeq => _lostSeq;

  bool get isLoggedIn {
    final d = _data;
    if (d == null) return false;
    if (d.mode == AipLoginMode.key) return d.keys.isNotEmpty;
    return d.refreshToken.isNotEmpty;
  }

  /// 界面上显示的账号：邮箱；密钥登录时显示密钥尾号。
  String get displayName {
    final d = _data;
    if (d == null) return '';
    if (d.mode == AipLoginMode.account) {
      final u = d.user;
      if (u == null) return '平台账号';
      return u.email.isNotEmpty ? u.email : u.username;
    }
    final k =
        d.keys[AipApp.claude] ??
        d.keys[AipApp.gpt] ??
        d.keys[AipApp.grok] ??
        '';
    return 'API 密钥 …${k.length >= 4 ? k.substring(k.length - 4) : k}';
  }

  /// App 里显示的昵称：平台账号的用户名，没有就用邮箱 @ 前面的部分；
  /// 用 API 密钥登录时没有账号信息，显示“API 密钥用户”。
  String get accountName {
    final d = _data;
    if (d == null) return '';
    if (d.mode == AipLoginMode.key) return 'API 密钥用户';
    final u = d.user;
    final username = u?.username.trim() ?? '';
    if (username.isNotEmpty) return username;
    final email = u?.email.trim() ?? '';
    final at = email.indexOf('@');
    final local = at > 0 ? email.substring(0, at) : email;
    return local.isNotEmpty ? local : '平台用户';
  }

  /// 从平台取一次账号资料，更新用户名和邮箱（用户可能在网站上改过）。
  /// 取不到时保持现状。返回有没有变化。
  Future<bool> refreshProfile() async {
    final d = _data;
    if (d == null || d.mode != AipLoginMode.account) return false;
    try {
      final r = await call('GET', '/user/profile');
      if (r is! Map) return false;
      final old = d.user;
      final email = (r['email'] ?? '').toString();
      final next = GatewayUser(
        id: r['id'] is num ? (r['id'] as num).toInt() : (old?.id ?? 0),
        email: email.isNotEmpty ? email : (old?.email ?? ''),
        username: (r['username'] ?? '').toString(),
      );
      // 账号编号决定本地数据目录，不在这里改
      if (old != null && old.id > 0 && next.id != old.id) return false;
      if (old != null &&
          old.email == next.email &&
          old.username == next.username) {
        return false;
      }
      d.user = next;
      await _save();
      notifyListeners();
      return true;
    } on ApiError {
      return false;
    }
  }

  /// 本地数据按它分目录：平台账号用账号编号，密钥登录用密钥的摘要（不可逆，看不出密钥）。
  String get scopeId {
    final d = _data;
    if (d == null) return '';
    if (d.mode == AipLoginMode.account && d.user != null && d.user!.id > 0) {
      return 'u${d.user!.id}';
    }
    final k =
        d.keys[AipApp.claude] ??
        d.keys[AipApp.gpt] ??
        d.keys[AipApp.grok] ??
        d.refreshToken;
    return 'k${crypto.sha256.convert(utf8.encode(k)).toString().substring(0, 12)}';
  }

  /// 读出保存的会话。返回值：之前是否保存过会话（不管现在还能不能用）。
  /// 读不出来、解不开、内容不完整时，把安全存储清空，按未登录处理——
  /// 不带着一个坏的状态继续跑。
  Future<bool> load() async {
    String? raw;
    try {
      raw = await _store.read(storageKey);
    } catch (_) {
      // 系统密钥库被重置、数据损坏等
      _data = null;
      await _clearStore();
      return true;
    }
    if (raw == null || raw.isEmpty) {
      _data = null;
      return false;
    }
    try {
      _data = AipSessionData.fromJson(jsonDecode(raw));
    } catch (_) {
      _data = null;
    }
    if (!isLoggedIn) {
      // 内容认不出来，或者续期凭证已经被清掉：清干净，回登录页
      _data = null;
      await _clearStore();
    }
    return true;
  }

  Future<void> _clearStore() async {
    // 0.2.15：只删自己的会话键。以前用 clear() 清空整个安全存储，
    // 会把别的功能存的内容（例如备份加密密码）一起删掉。
    try {
      await _store.delete(storageKey);
    } catch (_) {}
  }

  Future<void> _save() async {
    final d = _data;
    if (d == null) {
      await _store.delete(storageKey);
    } else {
      final text = jsonEncode(d.toJson());
      aipDiag('session:write', {
        'chars': text.length,
        'refreshLen': d.refreshToken.length,
        'keyLens': d.keys.values.map((k) => k.length).join('/'),
      });
      await _store.write(storageKey, text);
    }
  }

  // ---------- 平台账号登录 ----------

  /// 返回非空表示需要两步验证：把它和验证码一起交给 [login2fa]。
  Future<String?> login(String email, String password) async {
    final r = await api.login(email.trim(), password);
    if (r.need2fa) return r.tempToken;
    await _finishAccountLogin(r.tokens!, email.trim());
    return null;
  }

  Future<void> login2fa(String tempToken, String code, String email) async {
    final t = await api.login2fa(tempToken, code.trim());
    await _finishAccountLogin(t, email.trim());
  }

  Future<void> _finishAccountLogin(AuthTokens t, String email) async {
    if (t.refreshToken.isEmpty) {
      throw ApiError('平台没有返回续期凭证，无法保持登录，请稍后重试。', code: 'BAD_DATA');
    }
    final u = t.user;
    final next = AipSessionData(
      mode: AipLoginMode.account,
      user: GatewayUser(
        id: u?.id ?? 0,
        email: (u?.email.isNotEmpty ?? false) ? u!.email : email,
        username: u?.username ?? '',
      ),
      refreshToken: t.refreshToken,
    );
    aipDiag('login:tokens', {'expiresIn': t.expiresIn, 'user': u?.id});
    _remember(t);
    // 密钥备好之后才算登录成功：中途失败时什么都不保存
    final previous = _data;
    _data = next;
    try {
      await provisionKeys();
    } catch (_) {
      _data = previous;
      _accessToken = '';
      rethrow;
    }
    _lostReason = null;
    aipDiag('login:save>');
    await _save();
    aipDiag('login:save<');
    notifyListeners();
  }

  void _remember(AuthTokens t) {
    _accessToken = t.accessToken;
    final secs = t.expiresIn - 60 < 60 ? 60 : t.expiresIn - 60;
    _accessExpiresAt = _now().add(Duration(seconds: secs));
  }

  // 同一时间只续一次：几个请求一起过期时不能各自去续（续期令牌可能是一次性的）
  Future<void>? _refreshing;

  Future<void> _refresh([String hint = '']) {
    return _refreshing ??= _doRefresh(hint).whenComplete(() {
      _refreshing = null;
    });
  }

  Future<void> _doRefresh(String hint) async {
    final d = _data;
    final rt = d?.refreshToken ?? '';
    if (d == null || rt.isEmpty) {
      if (_lostReason != null) {
        // 0.2.15：已经失效之后又有请求失败：换个新序号并通知界面（用户点过“稍后”也能再提示一次）
        _lostSeq++;
        notifyListeners();
      }
      throw ApiError(
        expiredText(_lostReason ?? ''),
        status: 401,
        code: 'NO_SESSION',
      );
    }
    try {
      final t = await api.refresh(rt);
      _remember(t);
      if (t.refreshToken.isNotEmpty && t.refreshToken != rt) {
        d.refreshToken = t.refreshToken;
        await _save();
      }
    } on ApiError catch (e) {
      if (e.status == 401 || e.status == 400) {
        var reason = (e.code.isNotEmpty ? e.code : hint).toUpperCase();
        if (!RegExp(r'^[A-Z0-9_]{1,40}$').hasMatch(reason)) reason = '';
        // 续期令牌已经没用了：清掉，等用户重新登录。密钥留着，
        // 聊天还能继续用到用户确认重新登录为止
        d.refreshToken = '';
        _accessToken = '';
        _lostReason = reason;
        _lostSeq++;
        AipErrorSink.report('NO_SESSION', 'login', http: e.status);
        await _save();
        notifyListeners();
        throw ApiError(expiredText(reason), status: 401, code: 'NO_SESSION');
      }
      rethrow;
    }
  }

  /// 带登录令牌的账号接口请求：令牌过期先续，被拒绝（401）续一次再试。
  Future<dynamic> call(
    String method,
    String path, {
    Object? body,
    Map<String, Object?>? query,
  }) async {
    if (keyMode) {
      throw ApiError('使用 API 密钥登录时无法进行此操作，请改用平台账号登录。', code: 'KEY_MODE');
    }
    if (_accessToken.isEmpty || _now().isAfter(_accessExpiresAt)) {
      await _refresh();
    }
    final used = _accessToken;
    try {
      return await api.raw(method, path, body: body, query: query, token: used);
    } on ApiError catch (e) {
      if (e.status != 401) rethrow;
      // 别的请求已经续过了就直接用新的；否则自己续一次
      if (_accessToken == used) await _refresh(e.code);
      return api.raw(
        method,
        path,
        body: body,
        query: query,
        token: _accessToken,
      );
    }
  }

  // ---------- 专用密钥 ----------

  /// 为这台手机取或新建专用密钥（Claude、GPT、Grok 各一把）。
  /// 已有同名的专用密钥就复用；账号没有对应分组的那一边跳过。
  /// 两边都没有可用分组时报错。
  Future<void> provisionKeys() async {
    final d = _data;
    if (d == null || d.mode != AipLoginMode.account) return;
    final model = await _deviceModel();
    final results = await Future.wait([
      call(
        'GET',
        '/keys',
        query: {'page': 1, 'page_size': 500, 'search': 'Pilot'},
      ),
      call('GET', '/groups/available'),
    ]);
    aipDiag('provision:got-lists');
    final existing = gatewayItems(results[0]).map(GatewayKey.fromJson).toList();
    final groups = gatewayItems(results[1]).map(GatewayGroup.fromJson).toList();
    aipDiag('provision:lists', {
      'keys': existing.length,
      'groups': groups.length,
      'groupIds': groups.map((g) => g.id).join('/'),
      'user': d.user?.id,
    });

    final keys = <AipApp, String>{};
    final ids = <AipApp, int>{};
    final gids = <AipApp, int>{};
    var newKeys = 0;
    for (final app in AipApp.values) {
      final group = _groupFor(groups, app, d.groupIds[app]);
      if (group == null) continue;
      final name = buildPhoneKeyName(app, model);
      final allowed = eligibleGroups(groups, app).map((g) => g.id).toSet();
      final savedId = d.keyIds[app];
      // 正在用的那把先看（用户选过分组后，同名的新旧两把都在时不能挑错）
      final candidates =
          existing.where((k) => k.name == name && k.usable).toList()..sort(
            (a, b) => (a.id == savedId ? 0 : 1) - (b.id == savedId ? 0 : 1),
          );
      GatewayKey? mine;
      int? pickedGroup;
      for (final k in candidates) {
        aipDiag('provision:candidate', {
          'app': app.name,
          'keyId': k.id,
          'groupId': k.groupId,
        });
        if (!await _keyWorks(k.key)) continue;
        aipDiag('provision:candidate-works', {'keyId': k.id});
        if (k.groupId == group.id) {
          mine = k;
          pickedGroup = group.id;
          break;
        }
        // 不在选定的分组里：移到选定分组；移不了再看它原来的分组能不能用
        try {
          await call('PUT', '/keys/${k.id}', body: {'group_id': group.id});
          mine = k;
          pickedGroup = group.id;
          break;
        } on ApiError catch (e) {
          if (e.code == 'NETWORK' || e.code == 'NO_SESSION') rethrow;
        }
        if (k.groupId != null && allowed.contains(k.groupId)) {
          mine = k;
          pickedGroup = k.groupId;
          break;
        }
      }
      if (mine == null) {
        mine = await _createKey(app, model, group.id);
        pickedGroup = group.id;
        newKeys++;
      }
      keys[app] = mine.key;
      ids[app] = mine.id;
      gids[app] = pickedGroup!;
      aipDiag('provision:picked', {'app': app.name, 'keyId': mine.id});
    }
    if (keys.isEmpty) {
      AipErrorSink.report('GROUP', 'keys');
      throw ApiError('您的账号尚无可用的 Claude、GPT 或 Grok 分组，请联系客服开通。', code: 'GROUP');
    }
    lastNewKeys = newKeys;
    aipDiag('provision:done', {'newKeys': newKeys});
    d.keys
      ..clear()
      ..addAll(keys);
    d.keyIds
      ..clear()
      ..addAll(ids);
    d.groupIds
      ..clear()
      ..addAll(gids);
  }

  /// 这个应用该用的分组：用户选过、而且还能用就用它，否则按默认规则选。
  GatewayGroup? _groupFor(List<GatewayGroup> groups, AipApp app, int? savedId) {
    final gs = eligibleGroups(groups, app);
    if (gs.isEmpty) return null;
    if (savedId != null) {
      for (final g in gs) {
        if (g.id == savedId) return g;
      }
    }
    return pickGroup(groups, app);
  }

  Future<GatewayKey> _createKey(AipApp app, String model, int groupId) async {
    final created = await call(
      'POST',
      '/keys',
      body: {'name': buildPhoneKeyName(app, model), 'group_id': groupId},
    );
    final mine = GatewayKey.fromJson(
      created is Map
          ? Map<String, dynamic>.from(created)
          : <String, dynamic>{},
    );
    if (mine.key.isEmpty || mine.id == 0) {
      throw ApiError('平台没有返回新建的密钥，请稍后重试。', code: 'BAD_DATA');
    }
    return mine;
  }

  /// 设置页“分组”要显示的内容：每个应用可选的分组和当前分组。
  /// 用 API 密钥登录时没有分组可切换，返回 null。
  Future<Map<AipApp, AipGroupView>?> loadGroups() async {
    final d = _data;
    if (d == null || d.mode != AipLoginMode.account) return null;
    final results = await Future.wait([
      call('GET', '/groups/available'),
      call(
        'GET',
        '/keys',
        query: {'page': 1, 'page_size': 500, 'search': 'Pilot'},
      ),
    ]);
    final groups = gatewayItems(results[0]).map(GatewayGroup.fromJson).toList();
    final keys = gatewayItems(results[1]).map(GatewayKey.fromJson).toList();
    final out = <AipApp, AipGroupView>{};
    for (final app in AipApp.values) {
      final options = eligibleGroups(groups, app);
      if (options.isEmpty) continue;
      final id = d.keyIds[app];
      final key = d.keys[app] ?? '';
      GatewayKey? mine;
      for (final k in keys) {
        if (id != null && k.id == id) {
          mine = k;
          break;
        }
      }
      if (mine == null && key.isNotEmpty) {
        for (final k in keys) {
          if (k.key == key) {
            mine = k;
            break;
          }
        }
      }
      var currentId = mine?.groupId ?? d.groupIds[app];
      if (currentId != null && !options.any((g) => g.id == currentId)) {
        currentId = null;
      }
      out[app] = AipGroupView(options: options, currentId: currentId);
    }
    return out;
  }

  /// 切换某个应用的分组（照桌面端 setup.js 的 setGroup）：
  /// 把专用密钥移到新分组（密钥本身不变）；移不了就新建一把再删旧的。
  /// 选完马上保存，后续请求用的就是这把密钥，所以立即生效。
  Future<void> setGroup(AipApp app, GatewayGroup target) async {
    final d = _data;
    if (d == null || d.mode != AipLoginMode.account) {
      throw ApiError('使用 API 密钥登录时无法切换分组。', code: 'KEY_MODE');
    }
    // 0.2.9：Claude 允许选 claude_code_only 的 Anthropic 分组（需开着“Claude Code 模拟”）；GPT 规则不变。
    // 0.2.12：Grok 只能选 platform = grok 的分组。
    final ok = target.active && _groupPlatformMatches(target, app);
    if (!ok) {
      throw ApiError('这个分组不能用于 ${app.label}，请换一个。', code: 'BAD_GROUP');
    }
    final model = await _deviceModel();
    final key = d.keys[app] ?? '';
    final id = d.keyIds[app];
    if (key.isNotEmpty && id != null) {
      var moved = false;
      try {
        await call('PUT', '/keys/$id', body: {'group_id': target.id});
        moved = true;
      } on ApiError catch (e) {
        if (e.code == 'NETWORK' || e.code == 'NO_SESSION') rethrow;
      }
      if (moved) {
        d.groupIds[app] = target.id;
        await _save();
        notifyListeners();
        return;
      }
      // 移不了：新建一把放到新分组，再删旧的（删不掉就留在平台上，不再使用）
      final created = await _createKey(app, model, target.id);
      d.keys[app] = created.key;
      d.keyIds[app] = created.id;
      d.groupIds[app] = target.id;
      await _save();
      // 密钥换了：设置里记着的 apiKey 也得马上换，不然下一条聊天还带着已删的旧密钥
      AipProviderSync.settings?.applyAipSession();
      notifyListeners();
      try {
        await call('DELETE', '/keys/$id');
      } on ApiError catch (_) {}
      return;
    }
    // 这个应用还没有专用密钥：按选定分组新建一把
    final created = await _createKey(app, model, target.id);
    d.keys[app] = created.key;
    d.keyIds[app] = created.id;
    d.groupIds[app] = target.id;
    await _save();
    AipProviderSync.settings?.applyAipSession();
    notifyListeners();
  }

  /// 密钥本身还能不能用。余额不足、账号停用是账号的问题，密钥没坏；
  /// 连不上网时无法判断，把错误抛给调用方。
  Future<bool> _keyWorks(String key) async {
    try {
      await api.keyModels(key);
      return true;
    } on ApiError catch (e) {
      if (e.code == 'BAD_KEY') return false;
      if (e.code == 'BALANCE' || e.code == 'ACCOUNT') return true;
      rethrow;
    }
  }

  /// 启动后在后台核对一次专用密钥（在平台上被删了、停用了就重新备一把）。
  /// 返回密钥有没有变。出错时保持现状。
  Future<bool> recheckKeys() async {
    final d = _data;
    if (d == null || d.mode != AipLoginMode.account) return false;
    aipDiag('recheck:start');
    final before = jsonEncode({
      for (final e in d.keys.entries) e.key.name: e.value,
      'groupIds': {
        for (final e in d.groupIds.entries) e.key.name: e.value,
      },
    });
    try {
      await provisionKeys();
    } on ApiError {
      return false;
    }
    final after = jsonEncode({
      for (final e in d.keys.entries) e.key.name: e.value,
      'groupIds': {
        for (final e in d.groupIds.entries) e.key.name: e.value,
      },
    });
    if (before == after) return false;
    await _save();
    notifyListeners();
    return true;
  }

  // ---------- API 密钥登录 ----------

  /// 用一把或两把 API 密钥登录。逐把校验，全部通过才保存；
  /// 出错时 [ApiError.detail] 里带是第几把（从 0 起，只有一把时不带）。
  /// 同一个服务商以后面的一把为准。
  Future<void> loginWithKeys(List<String> input) async {
    final list = <String>[];
    for (final k in input) {
      final t = k.trim();
      if (t.isNotEmpty && !list.contains(t)) list.add(t);
    }
    if (list.isEmpty) {
      throw ApiError('请填写 API 密钥。', code: 'BAD_FORMAT');
    }
    final keys = <AipApp, String>{};
    for (var i = 0; i < list.length; i++) {
      final key = list[i];
      try {
        if (!RegExp(r'^sk-[^\s]{16,}$').hasMatch(key)) {
          throw ApiError('API 密钥格式不正确，请完整复制后重新粘贴。', code: 'BAD_FORMAT');
        }
        final ids = await api.keyModels(key);
        final apps = <AipApp>[
          if (ids.any(isClaudeModelId)) AipApp.claude,
          if (ids.any(isGptModelId)) AipApp.gpt,
          if (ids.any(isGrokModelId)) AipApp.grok,
        ];
        if (apps.isEmpty) {
          throw ApiError(
            '该 API 密钥所在的分组暂不支持 Claude、GPT 或 Grok，请更换 API 密钥。',
            code: 'NO_APPS',
          );
        }
        for (final a in apps) {
          keys[a] = key;
        }
      } on ApiError catch (e) {
        if (list.length > 1) {
          throw ApiError(
            '第 ${i + 1} 把密钥：${e.message}',
            status: e.status,
            code: e.code,
            detail: 'index=$i',
          );
        }
        rethrow;
      }
    }
    _accessToken = '';
    _lostReason = null;
    _data = AipSessionData(mode: AipLoginMode.key, keys: keys);
    await _save();
    notifyListeners();
  }

  // ---------- 退出 ----------

  /// 退出登录：清掉安全存储里的全部凭证。本地聊天记录不删（按账号分目录保留）。
  /// 这台手机的专用密钥留在平台上，下次登录同一账号时复用。
  Future<void> logout() async {
    final rt = _data?.refreshToken ?? '';
    _data = null;
    _accessToken = '';
    _lostReason = null;
    await _save();
    if (rt.isNotEmpty) {
      // 让平台撤销续期令牌；最多等几秒，连不上也照常退出
      await api
          .revoke(rt)
          .timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    notifyListeners();
  }
}
