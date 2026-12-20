// 思考卡片（0.2.9）：耗时文案。
//
// 以前显示的是 “(7.1s)”“(0.0s)”“(113.2s)”——英文单位、长时间难读、不到 1 秒像出错。
// 现在统一成中文：“思考中 3 秒”（还在思考）/“思考了 12 秒”（已结束），不足 1 秒按 1 秒算。
import '../core/models/chat_message.dart';
import '../core/models/message_part.dart';
import '../features/chat/utils/thinking_tag_parser.dart';

String aipThinkingElapsedLabel(int ms, {required bool loading}) {
  final seconds = (ms / 1000).round();
  final s = seconds < 1 ? 1 : seconds;
  return loading ? '思考中 $s 秒' : '思考了 $s 秒';
}

/// 思考卡片（0.2.10）：这条消息里有没有思考内容。
/// 用于“默认不显示思考卡片，第一次遇到思考内容时轻提示问一次要不要显示”。
bool aipMessageHasThinking(ChatMessage message) {
  if (message.role != 'assistant') return false;
  if ((message.reasoningText ?? '').trim().isNotEmpty) return true;
  if ((message.reasoningSegmentsJson ?? '').trim().isNotEmpty) return true;
  for (final part in message.parts) {
    if (part is ReasoningPart && part.text.trim().isNotEmpty) return true;
  }
  final content = message.content;
  if (content.contains('<') && content.length <= 200000) {
    final parsed = ThinkingTagParser.parseLegacyInlineBlocks(content);
    if (parsed.thinkingTexts.any((t) => t.trim().isNotEmpty)) return true;
  }
  return false;
}

/// 思考卡片（0.2.10）：这次要不要弹“要不要显示思考过程”的轻提示——
/// 只在没开、还没问过、并且真遇到了带思考内容的消息时问一次。
bool aipShouldAskShowThinking({
  required bool showThinking,
  required bool promptSeen,
  required Iterable<ChatMessage> messages,
}) {
  if (showThinking || promptSeen) return false;
  return messages.any(aipMessageHasThinking);
}

/// 首次遇到思考内容时的提示文案（写明打开 / 关闭的具体路径）。
const String aipThinkingPromptMessage =
    '已隐藏思考过程。可在 设置 → Pilot 配置 → Claude 请求 里打开或关闭“显示思考过程”';
const String aipThinkingPromptAction = '开启';
