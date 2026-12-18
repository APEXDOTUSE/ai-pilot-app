// 网关（sub2api）接口。逻辑照桌面端 keystone/src/main/api.js：
// 账号密码登录（含两步验证）、令牌续期、密钥和分组、余额用量，
// 以及只凭 API 密钥能做的两件事（查模型清单、查用量）。
//
// 这里只管“发请求、认结果”，不保存任何东西；会话状态在 aip_session.dart。
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'aip_config.dart';
import 'aip_diag.dart';
import 'aip_error_sink.dart';

class ApiError implements Exception {
  ApiError(this.message, {this.status = 0, this.code = '', this.detail});

  /// 给用户看的中文说明。
  final String message;

  /// HTTP 状态；0 表示没连上，或者这个错误不按登录失效处理。
  final int status;

  /// 平台给的 reason，或本地的分类（NETWORK、BAD_KEY、NO_SESSION……）。
  final String code;

  /// 技术细节（英文原文等），不直接显示。
  final String? detail;

  @override
  String toString() => message;
}

/// 账号密码登录的结果：要么拿到令牌，要么需要两步验证。
class LoginResult {
  const LoginResult.tokens(AuthTokens this.tokens) : tempToken = null;
  const LoginResult.need2fa(String this.tempToken) : tokens = null;

  final AuthTokens? tokens;
  final String? tempToken;
  bool get need2fa => tempToken != null;
}

class AuthTokens {
  const AuthTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresIn,
    this.user,
  });

  final String accessToken;

  /// 续期时平台可能不换新的，这时为空，沿用原来的。
  final String refreshToken;
  final int expiresIn;
  final GatewayUser? user;

  static AuthTokens fromJson(Map<String, dynamic> j) => AuthTokens(
    accessToken: (j['access_token'] ?? '').toString(),
    refreshToken: (j['refresh_token'] ?? '').toString(),
    expiresIn: j['expires_in'] is num ? (j['expires_in'] as num).toInt() : 3600,
    user: j['user'] is Map
        ? GatewayUser.fromJson(Map<String, dynamic>.from(j['user'] as Map))
        : null,
  );
}

class GatewayUser {
  const GatewayUser({required this.id, this.email = '', this.username = ''});

  final int id;
  final String email;
  final String username;

  static GatewayUser fromJson(Map<String, dynamic> j) => GatewayUser(
    id: j['id'] is num ? (j['id'] as num).toInt() : 0,
    email: (j['email'] ?? '').toString(),
    username: (j['username'] ?? '').toString(),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'email': email,
    'username': username,
  };
}

class GatewayGroup {
  const GatewayGroup({
    required this.id,
    required this.name,
    required this.platform,
    this.claudeCodeOnly = false,
    this.status = '',
  });

  final int id;
  final String name;

  /// anthropic / openai / gemini……
  final String platform;
  final bool claudeCodeOnly;
  final String status;

  bool get active => status.isEmpty || status == 'active';

  static GatewayGroup fromJson(Map<String, dynamic> j) => GatewayGroup(
    id: j['id'] is num ? (j['id'] as num).toInt() : 0,
    name: (j['name'] ?? '').toString(),
    platform: (j['platform'] ?? '').toString(),
    claudeCodeOnly: j['claude_code_only'] == true,
    status: (j['status'] ?? '').toString(),
  );
}

class GatewayKey {
  const GatewayKey({
    required this.id,
    required this.name,
    required this.key,
    required this.status,
    this.groupId,
  });

  final int id;
  final String name;
  final String key;
  final String status;
  final int? groupId;

  /// 能直接拿来用：启用中，而且平台返回的是完整密钥（不是打了码的）。
  bool get usable =>
      status == 'active' &&
      key.isNotEmpty &&
      !RegExp(r'[*•]|\.\.\.').hasMatch(key);

  static GatewayKey fromJson(Map<String, dynamic> j) => GatewayKey(
    id: j['id'] is num ? (j['id'] as num).toInt() : 0,
    name: (j['name'] ?? '').toString(),
    key: (j['key'] ?? '').toString(),
    status: (j['status'] ?? '').toString(),
    groupId: j['group_id'] is num ? (j['group_id'] as num).toInt() : null,
  );
}

/// 网关拒绝请求时给的原因代码（INSUFFICIENT_BALANCE、USER_INACTIVE……）。
/// 读不出来返回空字符串。
String gatewayReason(String body) {
  Object? j;
  try {
    j = jsonDecode(body);
  } catch (_) {
    return '';
  }
  if (j is! Map) return '';
  Object? c;
  if (j['code'] is String) {
    c = j['code'];
  } else if (j['error'] is Map) {
    final e = j['error'] as Map;
    c = e['code'] ?? e['type'];
  } else {
    c = j['reason'];
  }
  final s = (c ?? '').toString().toUpperCase();
  return RegExp(r'^[A-Z0-9_]{1,40}$').hasMatch(s) ? s : '';
}

const String kNetworkErrorText = '无法连接平台，请检查网络后重试。';
const String kBalanceText = '平台账号余额不足，请充值后重试。';
const String kBalanceKeyText = '该 API 密钥所属的平台账号余额不足，请充值后重试。';
const String kInactiveText = '平台账号已停用，请联系客服。';
const String kInactiveKeyText = '该 API 密钥所属的平台账号已停用，请联系客服。';
const String kExpiredText = '登录已过期，请重新登录。';
const String kRevokedText = '登录已失效，可能是因为在平台上修改了密码，请使用新密码重新登录。';

String expiredText(String reason) =>
    reason == 'TOKEN_REVOKED' ? kRevokedText : kExpiredText;

final RegExp _hasChinese = RegExp(r'[一-龥]');

class GatewayApi {
  GatewayApi({
    http.Client? client,
    this.origin = AipConfig.gatewayOrigin,
    this.timeout = const Duration(seconds: 20),
  }) : _client = client ?? http.Client();

  final http.Client _client;
  final String origin;
  final Duration timeout;

  void close() => _client.close();

  // ---- 账号接口（/api/v1/...）----

  /// 发一个账号接口请求，返回平台包在 data 里的内容。
  Future<dynamic> raw(
    String method,
    String path, {
    Object? body,
    String? token,
    Map<String, Object?>? query,
  }) async {
    final q = <String, String>{};
    query?.forEach((k, v) {
      if (v != null && v.toString().isNotEmpty) q[k] = v.toString();
    });
    final uri = Uri.parse(
      '$origin/api/v1$path',
    ).replace(queryParameters: q.isEmpty ? null : q);
    final headers = <String, String>{
      'Accept': 'application/json',
      'Accept-Language': 'zh-CN',
      if (body != null) 'Content-Type': 'application/json',
      if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
    };
    http.Response res;
    aipDiag('http>', {'m': method, 'p': path});
    try {
      final req = http.Request(method, uri)..headers.addAll(headers);
      if (body != null) req.body = jsonEncode(body);
      res = await http.Response.fromStream(
        await _client.send(req).timeout(timeout),
      ).timeout(timeout);
    } catch (e) {
      AipErrorSink.report('NET', AipErrorSink.whereOf(path));
      throw ApiError(
        kNetworkErrorText,
        code: 'NETWORK',
        detail: '$method $path ${e.runtimeType}',
      );
    }
    aipDiag('http<', {
      'm': method,
      'p': path,
      'status': res.statusCode,
      'bytes': res.bodyBytes.length,
    });
    Object? data;
    try {
      data = jsonDecode(utf8.decode(res.bodyBytes));
    } catch (_) {
      // 不是 JSON
    }
    final map = data is Map ? data : null;
    final ok = res.statusCode >= 200 && res.statusCode < 300;
    final platformCode = map?['code'];
    if (!ok || (platformCode is num && platformCode != 0)) {
      // 平台的说明是中文时直接显示；英文原文只进 detail
      final said = map?['message'] ?? map?['error'];
      final zh = said is String && _hasChinese.hasMatch(said);
      final reason = (map?['reason'] ?? map?['error_code'] ?? '').toString();
      String? detail;
      if (!zh) {
        detail = '$method $path HTTP ${res.statusCode}';
        if (said is String) {
          detail += ' ${said.length > 300 ? said.substring(0, 300) : said}';
        }
      }
      AipErrorSink.report(
        AipErrorSink.codeOfHttp(res.statusCode, reason),
        AipErrorSink.whereOf(path),
        http: res.statusCode,
      );
      throw ApiError(
        zh ? said : '平台暂时无法处理请求（HTTP ${res.statusCode}），请稍后重试。',
        status: res.statusCode,
        code: reason,
        detail: detail,
      );
    }
    if (map != null && map.containsKey('data')) return map['data'];
    return data;
  }

  Future<LoginResult> login(String email, String password) async {
    dynamic r;
    try {
      r = await raw(
        'POST',
        '/auth/login',
        body: {'email': email, 'password': password},
      );
    } on ApiError catch (e) {
      if (e.status == 401 || e.status == 400) {
        throw ApiError('邮箱或密码不正确，请核对后重试。', status: e.status, code: e.code);
      }
      if (e.status == 403) {
        throw ApiError('该账号已被停用，请联系客服。', status: e.status, code: e.code);
      }
      if (e.status == 429) {
        throw ApiError('登录尝试过于频繁，请 1 分钟后重试。', status: e.status, code: e.code);
      }
      rethrow;
    }
    final m = _asMap(r);
    // 开启了两步验证：先返回临时凭证，由界面让用户输入验证器上的 6 位验证码
    if (m['requires_2fa'] == true) {
      return LoginResult.need2fa((m['temp_token'] ?? '').toString());
    }
    return LoginResult.tokens(_tokens(m));
  }

  Future<AuthTokens> login2fa(String tempToken, String code) async {
    try {
      return _tokens(
        _asMap(
          await raw(
            'POST',
            '/auth/login/2fa',
            body: {'temp_token': tempToken, 'totp_code': code},
          ),
        ),
      );
    } on ApiError catch (e) {
      if (e.status == 401 || e.status == 400) {
        throw ApiError('验证码不正确或已过期，请重新输入。', status: e.status, code: '2FA_CODE');
      }
      if (e.status == 429) {
        throw ApiError('尝试过于频繁，请 1 分钟后重试。', status: e.status);
      }
      rethrow;
    }
  }

  Future<AuthTokens> refresh(String refreshToken) async => _tokens(
    _asMap(
      await raw('POST', '/auth/refresh', body: {'refresh_token': refreshToken}),
    ),
  );

  /// 退出登录时让平台撤销这个续期令牌。失败不影响本地退出。
  Future<void> revoke(String refreshToken) async {
    try {
      await raw('POST', '/auth/logout', body: {'refresh_token': refreshToken});
    } catch (_) {}
  }

  AuthTokens _tokens(Map<String, dynamic> m) {
    final t = AuthTokens.fromJson(m);
    if (t.accessToken.isEmpty) {
      throw ApiError('平台返回的登录信息无法识别，请稍后重试。', code: 'BAD_DATA');
    }
    return t;
  }

  // ---- 只凭 API 密钥（/v1/...）----

  /// 这把密钥能用的模型 ID。401 / 403 时先看网关给的原因：
  /// 余额不足、账号停用是所属账号的问题，不报“密钥无效”。
  Future<List<String>> keyModels(String key) async {
    final res = await _keyGet('/v1/models', key);
    if (res.statusCode == 401 || res.statusCode == 403) {
      final why = gatewayReason(res.body);
      if (why == 'INSUFFICIENT_BALANCE') {
        throw ApiError(kBalanceKeyText, code: 'BALANCE');
      }
      if (why == 'USER_INACTIVE') {
        throw ApiError(kInactiveKeyText, code: 'ACCOUNT');
      }
      throw ApiError('API 密钥无效或已停用，请核对后重试。', code: 'BAD_KEY');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ApiError(
        '平台暂时无法处理请求（HTTP ${res.statusCode}），请稍后重试。',
        detail: 'GET /v1/models HTTP ${res.statusCode}',
      );
    }
    Object? j;
    try {
      j = jsonDecode(utf8.decode(res.bodyBytes));
    } catch (_) {}
    final data = j is Map ? j['data'] : null;
    if (data is! List) return const [];
    return [
      for (final m in data)
        if (m is Map && m['id'] is String && (m['id'] as String).isNotEmpty)
          m['id'] as String,
    ];
  }

  /// 只凭密钥能查到的用量（平台 /v1/usage）。
  Future<Map<String, dynamic>> keyUsage(String key) async {
    final res = await _keyGet('/v1/usage', key);
    if (res.statusCode == 401 || res.statusCode == 403) {
      if (gatewayReason(res.body) == 'USER_INACTIVE') {
        throw ApiError(kInactiveKeyText, code: 'ACCOUNT');
      }
      throw ApiError('API 密钥无效或已停用。', status: res.statusCode, code: 'BAD_KEY');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ApiError('平台暂时无法返回用量，请稍后重试。', status: res.statusCode);
    }
    try {
      final j = jsonDecode(utf8.decode(res.bodyBytes));
      if (j is Map) return Map<String, dynamic>.from(j);
    } catch (_) {}
    throw ApiError('平台返回的用量数据无法识别，请稍后重试。', code: 'BAD_DATA');
  }

  Future<http.Response> _keyGet(String path, String key) async {
    aipDiag('http>', {'m': 'GET', 'p': path});
    try {
      final res = await _client
          .get(
            Uri.parse('$origin$path'),
            headers: {
              'Authorization': 'Bearer $key',
              'Accept': 'application/json',
            },
          )
          .timeout(timeout);
      aipDiag('http<', {
        'm': 'GET',
        'p': path,
        'status': res.statusCode,
        'bytes': res.bodyBytes.length,
      });
      // /v1/usage 的 404 只是“这把密钥查不到用量”，不算错误
      final bad = res.statusCode < 200 || res.statusCode >= 300;
      if (bad && !(path == '/v1/usage' && res.statusCode == 404)) {
        AipErrorSink.report(
          AipErrorSink.codeOfHttp(res.statusCode, gatewayReason(res.body)),
          AipErrorSink.whereOf(path),
          http: res.statusCode,
        );
      }
      return res;
    } catch (e) {
      AipErrorSink.report('NET', AipErrorSink.whereOf(path));
      throw ApiError(
        kNetworkErrorText,
        code: 'NETWORK',
        detail: 'GET $path ${e.runtimeType}',
      );
    }
  }
}

Map<String, dynamic> _asMap(dynamic v) =>
    v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};

/// 平台的列表接口有的直接回数组，有的包在 items 里。
List<Map<String, dynamic>> gatewayItems(dynamic v) {
  final list = v is List ? v : (v is Map ? v['items'] : null);
  if (list is! List) return const [];
  return [
    for (final e in list)
      if (e is Map) Map<String, dynamic>.from(e),
  ];
}
