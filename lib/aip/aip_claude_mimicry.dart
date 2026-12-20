// AI Pilot（0.2.7）：发往本平台网关（claude-gpt.cc）的 Claude 请求按 Claude Code CLI 的请求格式补充。
//
// 除了 User-Agent 外，还补充：
//   - 请求头 anthropic-beta 非空（这里带 claude-code-20250219；原有的值合并保留）；
//   - 请求头 x-app 非空、anthropic-version 非空（原本就有）；
//   - 请求体 metadata.user_id（新 JSON 格式：device_id + session_id）；
//   - 请求体 system 是数组，且含以 x-anthropic-billing-header 开头、带 cc_entrypoint= 的块
//     （Claude Code CLI 的计费归因块；这里放在数组首块，原有 system 内容完整保留在后面）。
// 只在开关打开、且请求发往本平台网关时调用；其他服务商不受影响。system 里只有版本号和
// 由首条用户消息算出的 3 位指纹，不含任何密钥。
import 'dart:convert';

import 'package:crypto/crypto.dart';

const aipClaudeCodeBeta = 'claude-code-20250219';

/// 计费归因块里 cc_version 指纹用的盐（与 Claude Code CLI 一致）。
const _billingFingerprintSalt = '59cf53e54c78';

const _billingHeaderPrefix = 'x-anthropic-billing-header';
const _entrypointMarker = 'cc_entrypoint=';

/// 计算 Claude Code CLI 格式的 cc_version 指纹：取首条用户消息的 UTF-16 码元下标
/// 4、7、20（不足补 '0'），对 盐 + 采样 + 版本号 求 SHA-256，取十六进制前 3 位。
String aipBillingFingerprint(String firstUserText, String version) {
  final units = firstUserText.codeUnits;
  final sample = StringBuffer();
  for (final index in const [4, 7, 20]) {
    sample.writeCharCode(index < units.length ? units[index] : 0x30);
  }
  final digest = sha256
      .convert(utf8.encode('$_billingFingerprintSalt$sample$version'))
      .toString();
  return digest.substring(0, 3);
}

/// 计费归因块文本，形如：
/// `x-anthropic-billing-header: cc_version=2.1.326.<3位hex>; cc_entrypoint=cli;`
String aipBillingAttributionText(String firstUserText, String version) {
  final fingerprint = aipBillingFingerprint(firstUserText, version);
  return '$_billingHeaderPrefix: cc_version=$version.$fingerprint; '
      'cc_entrypoint=cli;';
}

/// messages 里第一条 role=user 的首段 text（字符串或第一个 text 块）。
String aipFirstUserText(Object? messages) {
  if (messages is! List) return '';
  for (final message in messages) {
    if (message is! Map || message['role'] != 'user') continue;
    final content = message['content'];
    if (content is String) return content;
    if (content is List) {
      for (final block in content) {
        if (block is Map && block['type'] == 'text') {
          final text = block['text'];
          return text is String ? text : '';
        }
      }
      return '';
    }
    return '';
  }
  return '';
}

/// 请求头 anthropic-beta：保留原有的值，补上 claude-code-20250219（已有就不重复）。
String aipMergedBetaHeader(String? existing) {
  final tokens = <String>[];
  final seen = <String>{};
  if (existing != null) {
    for (final raw in existing.split(',')) {
      final token = raw.trim();
      if (token.isEmpty || !seen.add(token)) continue;
      tokens.add(token);
    }
  }
  if (!seen.contains(aipClaudeCodeBeta)) {
    tokens.insert(0, aipClaudeCodeBeta);
  }
  return tokens.join(',');
}

/// 给请求头加上（或合并）anthropic-beta。会去掉大小写不同的同名键。
void applyAipClaudeCodeBeta(Map<String, String> headers) {
  String? existing;
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() != 'anthropic-beta') continue;
    existing = existing == null ? entry.value : '$existing,${entry.value}';
  }
  final merged = aipMergedBetaHeader(existing);
  headers.removeWhere((key, _) => key.toLowerCase() == 'anthropic-beta');
  headers['anthropic-beta'] = merged;
}

/// metadata.user_id：新 JSON 格式（CLI ≥ 2.1.78），与 sub2api 的 FormatMetadataUserID 一致。
String aipMetadataUserId({required String deviceId, required String sessionId}) =>
    jsonEncode({
      'device_id': deviceId,
      'account_uuid': '',
      'session_id': sessionId,
    });

final RegExp _legacyUserIdPattern = RegExp(
  r'^user_([a-fA-F0-9]{64})_account_([a-fA-F0-9-]*)_session_([a-fA-F0-9-]{36})$',
);

/// 对照 sub2api 的 ParseMetadataUserID：新 JSON 格式（device_id、session_id 非空）
/// 或旧格式 user_<64hex>_account_<可空>_session_<36位>。
bool aipIsValidMetadataUserId(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return false;
  if (trimmed.startsWith('{')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) return false;
      final device = decoded['device_id'];
      final session = decoded['session_id'];
      return device is String &&
          device.isNotEmpty &&
          session is String &&
          session.isNotEmpty;
    } catch (_) {
      return false;
    }
  }
  return _legacyUserIdPattern.hasMatch(trimmed);
}

/// system 是不是已经是带计费归因块的形态（数组里含这样的块，或字符串本身就是）。
bool aipHasBillingBlock(Object? system) {
  bool isBillingText(Object? text) =>
      text is String &&
      text.startsWith(_billingHeaderPrefix) &&
      text.contains(_entrypointMarker);
  if (system is String) return isBillingText(system);
  if (system is List) {
    for (final entry in system) {
      if (entry is Map && isBillingText(entry['text'])) return true;
    }
  }
  return false;
}

/// 把原 system（字符串或块数组）改成数组，首块放计费归因块，原有内容按原样保留在后面。
List<Map<String, dynamic>> aipSystemWithBilling(
  Object? system,
  String billingText,
) {
  final blocks = <Map<String, dynamic>>[];
  if (system is String) {
    if (system.isNotEmpty) blocks.add({'type': 'text', 'text': system});
  } else if (system is List) {
    for (final entry in system) {
      if (entry is Map) blocks.add(Map<String, dynamic>.from(entry));
    }
  }
  return [
    {'type': 'text', 'text': billingText},
    ...blocks,
  ];
}

/// 改请求体：补 system 计费归因块（已有就不动）和 metadata.user_id（已有合规的就保留）。
void applyAipClaudeCodeBody(
  Map<String, dynamic> body, {
  required String version,
  required String deviceId,
  required String sessionId,
}) {
  final system = body['system'];
  if (!aipHasBillingBlock(system)) {
    final billing = aipBillingAttributionText(
      aipFirstUserText(body['messages']),
      version,
    );
    body['system'] = aipSystemWithBilling(system, billing);
  } else if (system is String) {
    body['system'] = [
      {'type': 'text', 'text': system},
    ];
  }

  final rawMetadata = body['metadata'];
  final metadata = rawMetadata is Map
      ? <String, dynamic>{
          for (final entry in rawMetadata.entries)
            entry.key.toString(): entry.value,
        }
      : <String, dynamic>{};
  final existing = metadata['user_id'];
  if (existing is! String || !aipIsValidMetadataUserId(existing)) {
    metadata['user_id'] = aipMetadataUserId(
      deviceId: deviceId,
      sessionId: sessionId,
    );
  }
  body['metadata'] = metadata;
}
