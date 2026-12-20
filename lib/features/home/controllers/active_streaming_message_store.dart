// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-20. See MODIFICATIONS.md.
import '../../../core/models/chat_message.dart';

/// Keeps generation identity independent from the currently loaded timeline.
///
/// A conversation normally owns one generation (the primary slot, keyed by
/// conversation id). AI Pilot's "ask two models" adds parallel lanes: extra
/// generations of the same conversation, keyed by their assistant message id.
/// With no parallel lanes every method behaves exactly as before.
class ActiveStreamingMessageStore {
  final Map<String, ChatMessage> _messagesByConversation =
      <String, ChatMessage>{};

  /// conversation id -> (assistant message id -> latest snapshot)
  final Map<String, Map<String, ChatMessage>> _parallelByConversation =
      <String, Map<String, ChatMessage>>{};

  /// The primary generation of [conversationId].
  ChatMessage? operator [](String conversationId) {
    return _messagesByConversation[conversationId];
  }

  /// Whether any conversation currently has an in-flight assistant message.
  bool get isNotEmpty =>
      _messagesByConversation.isNotEmpty || _parallelByConversation.isNotEmpty;

  Set<String> get conversationIds => {
    ..._messagesByConversation.keys,
    ..._parallelByConversation.keys,
  };

  Set<String> get messageIds => {
    for (final message in _messagesByConversation.values) message.id,
    for (final lanes in _parallelByConversation.values) ...lanes.keys,
  };

  /// Registers or refreshes a generation. A message already registered as a
  /// parallel lane keeps its lane; anything else owns the primary slot.
  void put(ChatMessage message) {
    final lanes = _parallelByConversation[message.conversationId];
    if (lanes != null && lanes.containsKey(message.id)) {
      lanes[message.id] = message;
      return;
    }
    _messagesByConversation[message.conversationId] = message;
  }

  /// Registers [message] as an additional generation of its conversation,
  /// leaving the primary slot and other lanes untouched.
  void addParallel(ChatMessage message) {
    _parallelByConversation.putIfAbsent(
      message.conversationId,
      () => <String, ChatMessage>{},
    )[message.id] = message;
  }

  bool isParallel(ChatMessage message) =>
      _parallelByConversation[message.conversationId]?.containsKey(
        message.id,
      ) ??
      false;

  /// Parallel lanes of [conversationId], oldest first.
  List<ChatMessage> parallelOf(String conversationId) => List<ChatMessage>.of(
    _parallelByConversation[conversationId]?.values ?? const <ChatMessage>[],
  );

  /// Every in-flight message of [conversationId]: primary first, then lanes.
  List<ChatMessage> allOf(String conversationId) => [
    ?_messagesByConversation[conversationId],
    ...parallelOf(conversationId),
  ];

  /// Whether [conversationId] has an in-flight message other than [messageId].
  bool hasOther(String conversationId, String messageId) {
    final primary = _messagesByConversation[conversationId];
    if (primary != null && primary.id != messageId) return true;
    final lanes = _parallelByConversation[conversationId];
    return lanes != null && lanes.keys.any((id) => id != messageId);
  }

  /// The latest registered snapshot of [message], or null when it is not an
  /// in-flight generation.
  ChatMessage? latest(ChatMessage message) {
    final primary = _messagesByConversation[message.conversationId];
    if (primary?.id == message.id) return primary;
    return _parallelByConversation[message.conversationId]?[message.id];
  }

  bool isActive(ChatMessage message) {
    return _messagesByConversation[message.conversationId]?.id == message.id ||
        isParallel(message);
  }

  ChatMessage? cancellationTarget(
    String conversationId,
    List<ChatMessage> loadedMessages,
  ) {
    final active = _messagesByConversation[conversationId];
    if (active != null) return active;
    final lanes = _parallelByConversation[conversationId];
    for (var index = loadedMessages.length - 1; index >= 0; index--) {
      final message = loadedMessages[index];
      if (message.conversationId == conversationId &&
          message.role == 'assistant' &&
          message.isStreaming &&
          // A parallel lane is cancelled through its own path.
          !(lanes?.containsKey(message.id) ?? false)) {
        return message;
      }
    }
    return null;
  }

  void removeIfMatches(ChatMessage message) {
    if (_messagesByConversation[message.conversationId]?.id == message.id) {
      _messagesByConversation.remove(message.conversationId);
    }
    final lanes = _parallelByConversation[message.conversationId];
    if (lanes != null && lanes.remove(message.id) != null && lanes.isEmpty) {
      _parallelByConversation.remove(message.conversationId);
    }
  }
}
