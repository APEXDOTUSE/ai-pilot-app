// 对照 sub2api 0.2.30 的 ClaudeCodeValidator.Validate 逐条整理的 Dart 版，
// 只用于测试：给一条请求（路径、请求头、请求体）检查是否符合 Claude Code 请求格式。
// 来源：
//   backend/internal/service/claude_code_validator.go
//   backend/internal/service/metadata_userid.go（ParseMetadataUserID）
import 'dart:convert';

/// Claude Code 官方 System Prompt 模板（claudeCodeSystemPrompts）。
const List<String> s2aClaudeCodeSystemPrompts = [
  "You are Claude Code, Anthropic's official CLI for Claude.",
  "You are a Claude agent, built on Anthropic's Claude Agent SDK.",
  "You are Claude Code, Anthropic's official CLI for Claude, running within the Claude Agent SDK.",
  "You are a file search specialist for Claude Code, Anthropic's official CLI for Claude.",
  "You are a helpful AI assistant tasked with summarizing conversations.",
  'You are an interactive CLI tool that helps users',
];

const String s2aSecurityMonitorPrefix =
    'You are a security monitor for autonomous AI coding agents.';
const int _securityMonitorMinBytes = 10000;
const List<String> _securityMonitorMarkers = [
  '## Threat Model',
  '- `<transcript>`:',
  '## HARD BLOCK',
  '## SOFT BLOCK',
  '## Classification Process',
  '## Output Format',
  '<block>yes</block>',
  '<block>no</block>',
];

const String _billingHeaderPrefix = 'x-anthropic-billing-header';
const String _entrypointMarker = 'cc_entrypoint=';
const double _systemPromptThreshold = 0.5;

final RegExp _uaPattern = RegExp(
  r'^claude-cli/\d+\.\d+\.\d+',
  caseSensitive: false,
);
final RegExp _legacyUserId = RegExp(
  r'^user_([a-fA-F0-9]{64})_account_([a-fA-F0-9-]*)_session_([a-fA-F0-9-]{36})$',
);

class S2AParsedUserId {
  S2AParsedUserId(this.deviceId, this.accountUuid, this.sessionId, this.isNew);
  final String deviceId;
  final String accountUuid;
  final String sessionId;
  final bool isNew;
}

S2AParsedUserId? s2aParseMetadataUserId(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.startsWith('{')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) return null;
      final device = decoded['device_id'];
      final account = decoded['account_uuid'];
      final session = decoded['session_id'];
      if (device is! String || device.isEmpty) return null;
      if (session is! String || session.isEmpty) return null;
      return S2AParsedUserId(
        device,
        account is String ? account : '',
        session,
        true,
      );
    } catch (_) {
      return null;
    }
  }
  final match = _legacyUserId.firstMatch(trimmed);
  if (match == null) return null;
  return S2AParsedUserId(match.group(1)!, match.group(2)!, match.group(3)!, false);
}

/// 对应 Go 的 normalizePrompt：strings.Fields + 单空格连接。
String s2aNormalizePrompt(String text) => text
    .split(RegExp(r'\s+'))
    .where((part) => part.isNotEmpty)
    .join(' ');

Map<String, int> _bigrams(String s) {
  final runes = s.toLowerCase().runes.toList();
  final counts = <String, int>{};
  for (var i = 0; i < runes.length - 1; i++) {
    final bigram = String.fromCharCodes(runes.sublist(i, i + 2));
    counts[bigram] = (counts[bigram] ?? 0) + 1;
  }
  return counts;
}

/// 对应 Go 的 diceCoefficient（按 rune 切 bigram）。
double s2aDiceCoefficient(String a, String b) {
  if (a == b) return 1.0;
  if (a.runes.length < 2 || b.runes.length < 2) return 0.0;
  final bigramsA = _bigrams(a);
  final bigramsB = _bigrams(b);
  if (bigramsA.isEmpty || bigramsB.isEmpty) return 0.0;
  var intersection = 0;
  for (final entry in bigramsA.entries) {
    final countB = bigramsB[entry.key];
    if (countB != null) {
      intersection += entry.value < countB ? entry.value : countB;
    }
  }
  final totalA = bigramsA.values.fold<int>(0, (a, b) => a + b);
  final totalB = bigramsB.values.fold<int>(0, (a, b) => a + b);
  return 2 * intersection / (totalA + totalB);
}

double s2aBestSimilarityScore(String text) {
  final normalized = s2aNormalizePrompt(text);
  var best = 0.0;
  for (final template in s2aClaudeCodeSystemPrompts) {
    final score = s2aDiceCoefficient(normalized, s2aNormalizePrompt(template));
    if (score > best) best = score;
  }
  return best;
}

bool _isSecurityMonitor(List systemEntries) {
  for (final raw in systemEntries) {
    if (raw is! Map) continue;
    if (raw['type'] != 'text') continue;
    final text = raw['text'];
    if (text is! String) continue;
    if (utf8.encode(text).length < _securityMonitorMinBytes) continue;
    if (!text.startsWith(s2aSecurityMonitorPrefix)) continue;
    if (_securityMonitorMarkers.every(text.contains)) return true;
  }
  return false;
}

bool _hasClaudeCodeSystemPrompt(Map<String, dynamic>? body) {
  if (body == null) return false;
  if (body['model'] is! String) return false;
  final system = body['system'];
  if (system is! List) return false;
  if (_isSecurityMonitor(system)) return true;
  for (final raw in system) {
    if (raw is! Map) continue;
    final text = raw['text'];
    if (text is! String || text.isEmpty) continue;
    if (text.startsWith(_billingHeaderPrefix) &&
        text.contains(_entrypointMarker)) {
      return true;
    }
    if (s2aBestSimilarityScore(text) >= _systemPromptThreshold) return true;
  }
  return false;
}

bool _isMaxTokensOneBody(Map<String, dynamic>? body) {
  final value = body?['max_tokens'];
  return value is num && value == 1;
}

/// 对应 ClaudeCodeValidator.Validate。
/// [path] 是请求 URL 的路径（如 /v1/messages）；[headers] 的键必须是小写。
bool s2aClaudeCodeValidate({
  required String path,
  required Map<String, String> headers,
  Map<String, dynamic>? body,
  bool maxTokensOneHaikuProbeContext = false,
}) {
  // Step 1: User-Agent 检查
  final ua = headers['user-agent'] ?? '';
  if (!_uaPattern.hasMatch(ua)) return false;

  // Step 2: 非 messages 路径只要 UA 匹配就通过
  if (!path.contains('messages')) return true;

  // count_tokens 是 Claude Code 官方辅助请求，只要 UA
  if (path.endsWith('/messages/count_tokens')) return true;

  // Step 3: max_tokens=1 探测请求绕过（UA 已验证）
  if (maxTokensOneHaikuProbeContext) return true;
  if (_isMaxTokensOneBody(body)) return true;

  // Step 4.1: system
  if (!_hasClaudeCodeSystemPrompt(body)) return false;

  // Step 4.2: 必需的 headers（值不为空即可）
  if ((headers['x-app'] ?? '').isEmpty) return false;
  if ((headers['anthropic-beta'] ?? '').isEmpty) return false;
  if ((headers['anthropic-version'] ?? '').isEmpty) return false;

  // Step 4.3: metadata.user_id
  if (body == null) return false;
  final metadata = body['metadata'];
  if (metadata is! Map) return false;
  final userId = metadata['user_id'];
  if (userId is! String || userId.isEmpty) return false;
  if (s2aParseMetadataUserId(userId) == null) return false;

  return true;
}
