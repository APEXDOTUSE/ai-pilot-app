// 0.2.4 问题 6：对比回答里没被选中的那个回答（卡片 / 两栏里的另一路）也能直接删。
// 根因：另一路是 previewOnly，没有“更多”面板（onMore = null）；长按菜单里的“删除”落到
// onDelete ?? onMore 上 = 什么都不做，只有先把它选中（变成当前回答）才删得掉。
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/providers/tts_provider.dart';
import 'package:Kelivo/core/providers/user_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Kelivo/features/home/controllers/stream_controller.dart'
    as stream_ctrl;
import 'package:Kelivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Kelivo/features/home/services/tool_approval_service.dart';
import 'package:Kelivo/features/home/widgets/message_list_view.dart';
import 'package:Kelivo/features/chat/widgets/message_more_sheet.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

import '../support/business_test_harness.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('两栏里没被选中的回答：长按菜单的“删除”删它自己这个版本，不用先选中', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      // 横屏：对比自动左右两栏，另一路用完整的消息视图（previewOnly）
      tester.view.physicalSize = const Size(1400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final user = ChatMessage(
        id: 'u1',
        role: 'user',
        content: '问题',
        conversationId: 'c',
      );
      final claude = ChatMessage(
        id: 'a-claude',
        role: 'assistant',
        content: 'Claude 的回答',
        conversationId: 'c',
        groupId: 'g1',
        version: 0,
        providerId: AipConfig.claudeProviderKey,
        modelId: 'claude-opus-5-5',
      );
      final gpt = ChatMessage(
        id: 'a-gpt',
        role: 'assistant',
        content: 'GPT 的回答',
        conversationId: 'c',
        groupId: 'g1',
        version: 1,
        providerId: AipConfig.gptProviderKey,
        modelId: 'gpt-6.1-sol',
      );
      final deleted = <(String, MessageVersionDeleteScope)>[];
      await tester.pumpWidget(
        _Harness(
          messages: [user, claude],
          byGroup: {
            'u1': [user],
            'g1': [claude, gpt],
          },
          onDelete: (m, scope) async => deleted.add((m.id, scope)),
        ),
      );
      await tester.pumpAndSettle();
      final widgets = tester
          .widgetList<ChatMessageWidget>(find.byType(ChatMessageWidget))
          .toList();
      final other = widgets.firstWhere((w) => w.message.id == gpt.id);
      expect(other.onMore, isNull, reason: '另一路没有“更多”面板');
      expect(other.onDelete, isNotNull, reason: '但能直接删');
      other.onDelete!();
      expect(deleted, [(gpt.id, MessageVersionDeleteScope.current)]);

      // 选中的那个照旧走“更多”面板（里面有删除当前 / 其他 / 全部版本）
      final selected = widgets.firstWhere((w) => w.message.id == claude.id);
      expect(selected.onMore, isNotNull);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

/// 只给对比区读另一路正文用的假 ChatService。
class _Chat extends ChangeNotifier implements ChatService {
  _Chat(this.groups);
  final Map<String, List<ChatMessage>> groups;

  @override
  Future<List<ChatMessage>> loadMessagesForGroups(
    String conversationId,
    Iterable<String> groupIds,
  ) async => [for (final g in groupIds) ...?groups[g]];

  @override
  Future<Set<String>> loadFailedRevisionIds(
    String conversationId,
    Iterable<String> revisionIds,
  ) async => <String>{};

  @override
  void Function() registerGenUiSnapshotReader(GenUiSnapshotReader reader) =>
      () {};

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.isGetter ? null : super.noSuchMethod(invocation);
}

class _Harness extends StatefulWidget {
  const _Harness({
    required this.messages,
    required this.byGroup,
    required this.onDelete,
  });

  final List<ChatMessage> messages;
  final Map<String, List<ChatMessage>> byGroup;
  final Future<void> Function(ChatMessage, MessageVersionDeleteScope) onDelete;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  final scrollController = ScrollController();
  final listController = ListController();
  final processing = ValueNotifier<String?>(null);

  @override
  void dispose() {
    scrollController.dispose();
    listController.dispose();
    processing.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(
          create: (_) => SettingsProvider(createBusinessTestPreferences()),
        ),
        ChangeNotifierProvider(
          create: (_) =>
              AssistantProvider(preferences: createBusinessTestPreferences()),
        ),
        ChangeNotifierProvider(
          create: (_) =>
              UserProvider(preferences: createBusinessTestPreferences()),
        ),
        ChangeNotifierProvider(
          create: (_) =>
              TtsProvider(preferences: createBusinessTestPreferences()),
        ),
        ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
        ChangeNotifierProvider(create: (_) => ToolApprovalService()),
        ChangeNotifierProvider<ChatService>(
          create: (_) => _Chat(widget.byGroup),
        ),
      ],
      child: MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: MessageListView(
            scrollController: scrollController,
            listController: listController,
            messages: widget.messages,
            byGroup: widget.byGroup,
            versionSelections: const {'g1': 0},
            reasoning: const <String, stream_ctrl.ReasoningData>{},
            reasoningSegments:
                const <String, List<stream_ctrl.ReasoningSegmentData>>{},
            contentSplits: const <String, stream_ctrl.ContentSplitData>{},
            toolParts: const {},
            translations: const {},
            selecting: false,
            selectedItems: const {},
            dividerPadding: EdgeInsets.zero,
            processingFilesMessageId: processing,
            onDeleteMessage: widget.onDelete,
          ),
        ),
      ),
    );
  }
}
