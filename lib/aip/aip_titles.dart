// 对话标题相关的规则（0.1.9）。
//
// 新对话在第一轮回复结束之后才会自动起标题（上游的做法：回复完再用当前对话的模型问一次
// “给这段对话起个标题”）。所以第一轮回复期间，对话的标题还是默认的“新对话”：
//   - 通知上不显示“新对话”，改用用户第一条消息的开头；标题起好之后，还留在通知栏里的
//     完成通知会换成起好的标题；
//   - 自动起标题失败或回了空内容时，用用户第一条消息的开头当标题，不让对话一直叫“新对话”。
//     这样顶上的标题记成“临时”的：下一轮回复成功后再让模型起一次（最多再试 [maxRetries] 次）；
//     用户自己改过名的不再动。
import 'dart:convert';

/// 标题是“临时”的那些对话：对话编号 →（当时顶上的标题，已经重试过几次）。
/// 存在本机设置里；最多记 [_maxEntries] 个，超出时丢最早的。
class AipProvisionalTitles {
  const AipProvisionalTitles._(this._entries);
  factory AipProvisionalTitles.empty() => const AipProvisionalTitles._({});

  /// 模型起标题失败后最多再试几次（每次是在之后某一轮回复成功时）。
  static const int maxRetries = 3;
  static const int _maxEntries = 200;

  final Map<String, ({String title, int tries})> _entries;

  static AipProvisionalTitles decode(String? raw) {
    if (raw == null || raw.isEmpty) return AipProvisionalTitles.empty();
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return AipProvisionalTitles._({
        for (final e in map.entries)
          if (e.value case {'t': final String t, 'n': final int n})
            e.key: (title: t, tries: n),
      });
    } catch (_) {
      return AipProvisionalTitles.empty();
    }
  }

  String encode() => jsonEncode({
    for (final e in _entries.entries)
      e.key: {'t': e.value.title, 'n': e.value.tries},
  });

  bool get isEmpty => _entries.isEmpty;
  int get length => _entries.length;

  /// 这个对话现在的标题 [currentTitle] 还是不是当初顶上的那个临时标题
  /// （用户自己改过名就不是了）。
  bool isProvisional(String conversationId, String? currentTitle) {
    final e = _entries[conversationId];
    return e != null && e.title == (currentTitle ?? '').trim();
  }

  bool contains(String conversationId) => _entries.containsKey(conversationId);

  /// 记下：这个对话刚用 [title] 顶上了（或者又试了一次没成）。
  /// 试满 [maxRetries] 次后不再记，标题就定成这个。
  AipProvisionalTitles marked(String conversationId, String title) {
    final previous = _entries[conversationId];
    final tries = previous == null ? 0 : previous.tries + 1;
    final next = Map<String, ({String title, int tries})>.of(_entries)
      ..remove(conversationId);
    if (tries < maxRetries) {
      next[conversationId] = (title: title.trim(), tries: tries);
    }
    while (next.length > _maxEntries) {
      next.remove(next.keys.first);
    }
    return AipProvisionalTitles._(next);
  }

  /// 标题定下来了（模型起成了，或用户自己改了名）：去掉记号。
  AipProvisionalTitles cleared(String conversationId) {
    if (!_entries.containsKey(conversationId)) return this;
    return AipProvisionalTitles._(
      Map<String, ({String title, int tries})>.of(_entries)
        ..remove(conversationId),
    );
  }
}

abstract final class AipTitles {
  /// 取一段文字的开头当标题：压成一行，最多 [max] 个字，截断了加省略号。
  static String snippet(String text, {int max = 18}) {
    var s = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    // 去掉开头的 Markdown 记号（# 标题、> 引用、- 列表、代码围栏）
    s = s.replaceFirst(RegExp(r'^(?:[#>\-*]+\s*|`{3}\w*\s*)+'), '').trim();
    final chars = s.runes.toList();
    if (chars.length <= max) return s;
    return '${String.fromCharCodes(chars.take(max))}…';
  }

  /// 这个标题是不是“还没起名”（空的，或等于默认的“新对话”）。
  static bool isPlaceholder(String? title, String defaultTitle) {
    final t = (title ?? '').trim();
    return t.isEmpty || t == defaultTitle.trim();
  }

  /// 一轮回复成功结束后要不要去起标题。
  /// 上游只在“发新消息”的那一轮起（[newMessageRound]）。这里多两种：对话还没有名字、
  /// 或标题是临时的（[provisional]）时，“重新生成”成功后也起——否则第一轮回复失败或被停止、
  /// 用户点“重新生成”成功的话，这个对话会一直叫“新对话”，直到再发一条新消息。
  /// 定时任务（[scheduled]）不算。[defaultTitle] 为空表示这会儿拿不到默认名（界面不在了），按上游的来。
  static bool shouldGenerateAfterReply({
    required bool newMessageRound,
    required bool scheduled,
    required String? title,
    required String? defaultTitle,
    bool provisional = false,
  }) =>
      newMessageRound ||
      (!scheduled &&
          (provisional ||
              (defaultTitle != null && isPlaceholder(title, defaultTitle))));

  /// 起标题这一步要不要真的去问模型：对话还没名字，或者标题是临时的。
  static bool needsModelTitle({
    required String? title,
    required String defaultTitle,
    required bool provisional,
  }) => provisional || isPlaceholder(title, defaultTitle);

  /// 通知上用的标题：对话有名字就用名字；还没起名就用用户第一条消息的开头；
  /// 都没有时返回空串（调用方会换成“AI Pilot 对话”）。
  static String forNotification({
    required String? title,
    required String defaultTitle,
    required String? firstUserText,
  }) {
    if (!isPlaceholder(title, defaultTitle)) return title!.trim();
    return snippet(firstUserText ?? '');
  }
}
