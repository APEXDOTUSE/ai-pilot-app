// 测试用的假网关：在内存里模拟 sub2api 的用户端接口，不发任何真实请求。
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class FakeGateway {
  FakeGateway();

  // ---- 账号 ----
  String email = 'user@example.com';
  String username = 'tester';
  String password = 'correct-password';
  int userId = 42;
  bool require2fa = false;
  String totp = '123456';
  bool userInactive = false;

  // ---- 令牌 ----
  int _tokenSeq = 0;
  final Set<String> validAccess = <String>{};
  final Set<String> validRefresh = <String>{};
  int expiresIn = 3600;

  /// 续期时平台给的拒绝原因；非空表示续期一律被拒绝。
  String? refreshRejectReason;

  // ---- 分组和密钥 ----
  List<Map<String, dynamic>> groups = [
    {'id': 1, 'name': 'Claude-1', 'platform': 'anthropic', 'status': 'active'},
    {'id': 2, 'name': 'GPT-1', 'platform': 'openai', 'status': 'active'},
  ];

  /// 加上一个 Grok 分组（id 10，平台 grok），返回它的 id。默认不加，旧测试的“两把密钥”不变。
  int addGrokGroup({String name = 'Grok-1', String status = 'active'}) {
    groups.add({'id': 10, 'name': name, 'platform': 'grok', 'status': status});
    return 10;
  }
  final List<Map<String, dynamic>> keys = [];
  int _keySeq = 100;

  /// 密钥 → 它能列出的模型。没有登记的密钥按“无效”处理。
  final Map<String, List<String>> keyModels = {};

  /// 密钥 → 网关拒绝的原因代码（INSUFFICIENT_BALANCE、USER_INACTIVE）。
  final Map<String, String> keyRejects = {};

  /// 模拟平台不允许修改密钥分组（PUT /keys/{id} 一律 400）。
  bool rejectKeyUpdate = false;

  /// 模拟平台删除密钥失败（DELETE /keys/{id} 一律 500）。
  bool rejectKeyDelete = false;

  /// 模拟平台不允许新建密钥（POST /keys 一律 500）。
  bool rejectKeyCreate = false;

  /// 模拟平台取分组清单失败（GET /groups/available 一律 500）。
  bool rejectGroupList = false;

  // ---- 余额用量 ----
  double balance = 12.5;
  Map<String, dynamic> stats = {
    'today_actual_cost': 0.42,
    'today_tokens': 12345,
    'today_requests': 7,
  };
  final Map<String, Map<String, dynamic>> keyUsage = {};

  // ---- 记录 ----
  final List<String> log = [];
  final List<http.Request> requests = [];
  bool offline = false;

  int count(String entry) => log.where((e) => e == entry).length;

  http.Client client() => MockClient(_handle);

  String _issueAccess() {
    final t = 'access-${++_tokenSeq}';
    validAccess.add(t);
    return t;
  }

  String _issueRefresh() {
    final t = 'refresh-${++_tokenSeq}';
    validRefresh.add(t);
    return t;
  }

  Map<String, dynamic> _auth() => {
    'access_token': _issueAccess(),
    'refresh_token': _issueRefresh(),
    'expires_in': expiresIn,
    'token_type': 'Bearer',
    'user': {'id': userId, 'email': email, 'username': username},
  };

  http.Response _ok(Object? data) => http.Response.bytes(
    utf8.encode(jsonEncode({'code': 0, 'message': 'success', 'data': data})),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  http.Response _err(int status, String message, {String? reason}) =>
      http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'code': status,
            'message': message,
            if (reason != null) 'reason': reason,
          }),
        ),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );

  String addKey(
    String name,
    int groupId, {
    String status = 'active',
    String? value,
    List<String>? models,
  }) {
    final id = ++_keySeq;
    final key = value ?? 'sk-test-${id}abcdefghijklmnop';
    keys.add({
      'id': id,
      'name': name,
      'key': key,
      'status': status,
      'group_id': groupId,
    });
    final platform = groups
        .where((g) => g['id'] == groupId)
        .map((g) => g['platform'])
        .firstOrNull;
    keyModels[key] =
        models ??
        switch (platform) {
          'openai' => ['gpt-6.1-sol', 'gpt-5.6', 'text-embedding-3-small'],
          'grok' => [
            'grok-4.7',
            'grok-4.6',
            'grok-4.5',
            'grok-4.3',
            'grok-build-0.1',
            'grok-composer-2.5-fast',
            'grok-embedding-1',
          ],
          _ => ['claude-opus-5-5', 'claude-sonnet-5-5', 'claude-haiku-5-5'],
        };
    return key;
  }

  Future<http.Response> _handle(http.Request req) async {
    if (offline) throw http.ClientException('offline', req.url);
    requests.add(req);
    final path = req.url.path;
    log.add('${req.method} $path');

    // ---- 只凭密钥的接口 ----
    if (path == '/v1/models' || path == '/v1/usage') {
      final auth = req.headers['authorization'] ?? '';
      final key = auth.startsWith('Bearer ') ? auth.substring(7) : '';
      final reject = keyRejects[key];
      if (reject != null) {
        return http.Response(
          jsonEncode({'code': reject, 'message': 'rejected'}),
          reject == 'INSUFFICIENT_BALANCE' ? 403 : 401,
        );
      }
      final models = keyModels[key];
      final row = keys.where((k) => k['key'] == key).firstOrNull;
      if (models == null || (row != null && row['status'] != 'active')) {
        return http.Response(
          jsonEncode({
            'error': {
              'type': 'authentication_error',
              'message': 'Invalid API key',
            },
          }),
          401,
        );
      }
      if (path == '/v1/usage') {
        final u = keyUsage[key];
        if (u == null) return http.Response('not found', 404);
        return http.Response(jsonEncode(u), 200);
      }
      return http.Response(
        jsonEncode({
          'object': 'list',
          'data': [
            for (final m in models) {'id': m, 'object': 'model'},
          ],
        }),
        200,
      );
    }

    if (!path.startsWith('/api/v1')) return http.Response('not found', 404);
    final p = path.substring('/api/v1'.length);
    final body = req.body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(req.body) as Map<String, dynamic>;

    if (p == '/auth/login') {
      if (body['email'] != email || body['password'] != password) {
        return _err(
          401,
          'invalid email or password',
          reason: 'INVALID_CREDENTIALS',
        );
      }
      if (userInactive) {
        return _err(403, 'user is not active', reason: 'USER_INACTIVE');
      }
      if (require2fa) {
        return _ok({'requires_2fa': true, 'temp_token': 'temp-1'});
      }
      return _ok(_auth());
    }
    if (p == '/auth/login/2fa') {
      if (body['temp_token'] != 'temp-1' || body['totp_code'] != totp) {
        return _err(400, 'invalid totp code', reason: 'INVALID_TOTP');
      }
      return _ok(_auth());
    }
    if (p == '/auth/refresh') {
      final rt = body['refresh_token'];
      if (refreshRejectReason != null || !validRefresh.contains(rt)) {
        return _err(
          401,
          'refresh token invalid',
          reason: refreshRejectReason ?? 'REFRESH_TOKEN_INVALID',
        );
      }
      // 续期令牌一次性：旧的作废
      validRefresh.remove(rt);
      return _ok(_auth());
    }
    if (p == '/auth/logout') {
      validRefresh.remove(body['refresh_token']);
      return _ok({'message': 'Logged out successfully'});
    }

    // ---- 以下都要登录令牌 ----
    final auth = req.headers['authorization'] ?? '';
    final token = auth.startsWith('Bearer ') ? auth.substring(7) : '';
    if (!validAccess.contains(token)) {
      return _err(401, 'token expired', reason: 'TOKEN_EXPIRED');
    }

    if (p == '/groups/available' && req.method == 'GET') {
      if (rejectGroupList) return _err(500, 'internal error');
      return _ok(groups);
    }
    if (p == '/user/profile' && req.method == 'GET') {
      return _ok({
        'id': userId,
        'email': email,
        'username': username,
        'balance': balance,
      });
    }
    if (p == '/usage/dashboard/stats' && req.method == 'GET') return _ok(stats);
    if (p == '/keys' && req.method == 'GET') {
      final search = req.url.queryParameters['search'] ?? '';
      final items = keys
          .where(
            (k) => search.isEmpty || (k['name'] as String).contains(search),
          )
          .toList();
      return _ok({'items': items, 'total': items.length});
    }
    if (p == '/keys' && req.method == 'POST') {
      if (rejectKeyCreate) return _err(500, 'internal error');
      final name = (body['name'] ?? '').toString();
      if (name.isEmpty || utf8.encode(name).length > 100) {
        return _err(400, 'invalid name');
      }
      final gid = body['group_id'];
      if (!groups.any((g) => g['id'] == gid)) return _err(400, 'invalid group');
      addKey(name, gid as int);
      return _ok(keys.last);
    }
    final m = RegExp(r'^/keys/(\d+)$').firstMatch(p);
    if (m != null && req.method == 'PUT') {
      final id = int.parse(m.group(1)!);
      final row = keys.where((k) => k['id'] == id).firstOrNull;
      if (row == null) return _err(404, 'not found');
      if (rejectKeyUpdate) return _err(400, 'group change not allowed');
      if (body['group_id'] != null) row['group_id'] = body['group_id'];
      return _ok(row);
    }
    if (m != null && req.method == 'DELETE') {
      final id = int.parse(m.group(1)!);
      if (rejectKeyDelete) return _err(500, 'internal error');
      final before = keys.length;
      keys.removeWhere((k) => k['id'] == id);
      if (keys.length == before) return _err(404, 'not found');
      return _ok({'message': 'deleted'});
    }
    return _err(404, 'not found');
  }
}
