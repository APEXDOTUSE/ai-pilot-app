// 思考卡片 0.2.10：
//   - 默认不显示思考卡片（只显示回答）；
//   - 第一次遇到思考内容时轻提示问一次（写明 设置 → Pilot 配置 → Claude 请求，带“开启”）；
//   - 打开后思考内容默认折叠成一行（“思考了 N 秒”），点一下展开，再点折叠；
//   - 设置页里有“显示思考过程”开关，默认关。
import 'package:Kelivo/aip/aip_thinking.dart';
import 'package:Kelivo/aip/pages/aip_claude_identity_section.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Kelivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Kelivo/features/home/services/tool_approval_service.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/markdown/markdown_with_code_highlight.dart';
import 'package:Kelivo/shared/widgets/snackbar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';

ChatMessage _assistant({
  String content = '这是最终回答',
  String? reasoningText,
  List<MessagePart>? parts,
  String? segmentsJson,
}) => ChatMessage(
  id: 'm1',
  role: 'assistant',
  content: content,
  parts: parts,
  conversationId: 'c1',
  reasoningText: reasoningText,
  reasoningSegmentsJson: segmentsJson,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('有没有思考内容 / 该不该问一次', () {
    test('带思考内容的消息才认得出来（reasoningText / ReasoningPart / 分段 / 旧 <think>）', () {
      expect(aipMessageHasThinking(_assistant()), isFalse);
      expect(
        aipMessageHasThinking(_assistant(reasoningText: '先想一想')),
        isTrue,
      );
      expect(
        aipMessageHasThinking(
          _assistant(reasoningText: '   '),
        ),
        isFalse,
      );
      expect(
        aipMessageHasThinking(
          _assistant(parts: [const ReasoningPart('先想一想'), const TextPart('回答')]),
        ),
        isTrue,
      );
      expect(
        aipMessageHasThinking(_assistant(segmentsJson: '[{"text":"想"}]')),
        isTrue,
      );
      expect(
        aipMessageHasThinking(
          _assistant(content: '<think>先想一想</think>这是最终回答'),
        ),
        isTrue,
      );
      // 用户消息里的内容不算
      expect(
        aipMessageHasThinking(
          ChatMessage(
            id: 'u1',
            role: 'user',
            content: '你好',
            conversationId: 'c1',
            reasoningText: '不是助手的',
          ),
        ),
        isFalse,
      );
    });

    test('只在没开、没问过、并且遇到了思考内容时问一次', () {
      final plain = [_assistant()];
      final thinking = [_assistant(reasoningText: '先想一想')];
      bool ask({
        bool show = false,
        bool seen = false,
        List<ChatMessage> messages = const [],
      }) => aipShouldAskShowThinking(
        showThinking: show,
        promptSeen: seen,
        messages: messages,
      );

      expect(ask(messages: plain), isFalse);
      expect(ask(messages: thinking), isTrue);
      expect(ask(show: true, messages: thinking), isFalse);
      expect(ask(seen: true, messages: thinking), isFalse);
    });

    test('提示文案写明打开 / 关闭的路径，动作为“开启”', () {
      expect(aipThinkingPromptMessage, contains('设置 → Pilot 配置 → Claude 请求'));
      expect(aipThinkingPromptMessage, contains('显示思考过程'));
      expect(aipThinkingPromptMessage, contains('打开或关闭'));
      expect(aipThinkingPromptAction, '开启');
    });
  });

  group('设置项', () {
    test('默认：不显示思考过程、没问过、折叠', () async {
      final settings = SettingsProvider(createBusinessTestPreferences());
      await settings.loaded;
      addTearDown(settings.dispose);
      expect(settings.aipShowThinking, isFalse);
      expect(settings.aipThinkingPromptSeen, isFalse);
      expect(settings.aipThinkingExpanded, isFalse);
    });

    test('打开 / 问过了会记住', () async {
      final prefs = createBusinessTestPreferences();
      final settings = SettingsProvider(prefs);
      await settings.loaded;
      addTearDown(settings.dispose);
      await settings.setAipShowThinking(true);
      await settings.markAipThinkingPromptSeen();
      await settings.setAipThinkingExpanded(true);
      expect(settings.aipShowThinking, isTrue);
      expect(settings.aipThinkingPromptSeen, isTrue);
      expect(settings.aipThinkingExpanded, isTrue);

      // 重新读回来还是开着 / 问过了 / 展开过
      final again = SettingsProvider(prefs);
      await again.loaded;
      addTearDown(again.dispose);
      expect(again.aipShowThinking, isTrue);
      expect(again.aipThinkingPromptSeen, isTrue);
      expect(again.aipThinkingExpanded, isTrue);
    });

    testWidgets('设置页“Claude 请求”里有“显示思考过程”开关，带说明，点了记住', (tester) async {
      final settings = SettingsProvider(createBusinessTestPreferences());
      await tester.runAsync(() => settings.loaded);
      addTearDown(settings.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsProvider>.value(
          value: settings,
          child: const MaterialApp(
            home: Scaffold(body: AipClaudeIdentitySection()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('显示思考过程'), findsOneWidget);
      expect(find.textContaining('折叠成一行'), findsOneWidget);
      final tile = find.byKey(const ValueKey('aip-thinking-switch'));
      expect(tile, findsOneWidget);
      expect(tester.widget<SwitchListTile>(tile).value, isFalse);

      await tester.tap(tile);
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pumpAndSettle();
      expect(settings.aipShowThinking, isTrue);
      expect(tester.widget<SwitchListTile>(tile).value, isTrue);

      await tester.tap(tile);
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pumpAndSettle();
      expect(settings.aipShowThinking, isFalse);
    });

    testWidgets('轻提示：显示路径文案，点“开启”就把设置打开', (tester) async {
      final settings = SettingsProvider(createBusinessTestPreferences());
      await tester.runAsync(() => settings.loaded);
      addTearDown(settings.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsProvider>.value(
          value: settings,
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) =>
                AppSnackBarOverlay(child: child ?? const SizedBox.shrink()),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: TextButton(
                    onPressed: () => showAppSnackBar(
                      context,
                      message: aipThinkingPromptMessage,
                      duration: const Duration(seconds: 8),
                      actionLabel: aipThinkingPromptAction,
                      onAction: () => settings.setAipShowThinking(true),
                    ),
                    child: const Text('弹'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('弹'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('设置 → Pilot 配置 → Claude 请求'), findsOneWidget);
      expect(find.text('开启'), findsOneWidget);
      expect(settings.aipShowThinking, isFalse);

      await tester.tap(find.text('开启'));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
      expect(settings.aipShowThinking, isTrue);
      // 让提示条的计时器走完，免得留下 pending timer
      await tester.pump(const Duration(seconds: 10));
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('聊天里的思考卡片', () {
    Future<SettingsProvider> pumpMessage(
      WidgetTester tester, {
      required bool showThinkingCards,
    }) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final settings = SettingsProvider(createBusinessTestPreferences());
      await tester.runAsync(() => settings.loaded);
      addTearDown(settings.dispose);
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);
      final message = ChatMessage(
        id: 'm1',
        role: 'assistant',
        content: '这是最终回答',
        conversationId: 'c1',
        reasoningText: '先想一想这个问题的关键',
        reasoningStartAt: t0,
        reasoningFinishedAt: t0.add(const Duration(seconds: 5)),
      );
      final expanded = ValueNotifier<bool>(false);
      addTearDown(expanded.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider(create: (_) => ToolApprovalService()),
            ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(
                child: ValueListenableBuilder<bool>(
                  valueListenable: expanded,
                  builder: (context, isExpanded, _) => ChatMessageWidget(
                    message: message,
                    showModelIcon: false,
                    showTokenStats: false,
                    showThinkingCards: showThinkingCards,
                    reasoningText: message.reasoningText,
                    reasoningExpanded: isExpanded,
                    reasoningSegments: [
                      ReasoningSegment(
                        text: message.reasoningText!,
                        expanded: isExpanded,
                        loading: false,
                        startAt: message.reasoningStartAt,
                        finishedAt: message.reasoningFinishedAt,
                        onToggle: () => expanded.value = !expanded.value,
                      ),
                    ],
                    reasoningStartAt: message.reasoningStartAt,
                    reasoningFinishedAt: message.reasoningFinishedAt,
                    onToggleReasoning: () => expanded.value = !expanded.value,
                    onRegenerate: () {},
                    onMore: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      return settings;
    }

    // 回答 / 思考正文是 markdown 渲染的（不是 Text 控件），按内容找。
    Finder shows(String part) => find.byWidgetPredicate(
      (w) => w is MarkdownWithCodeHighlight && w.text.contains(part),
    );

    testWidgets('默认不显示思考卡片：只有回答，没有耗时行、没有思考内容', (tester) async {
      await pumpMessage(tester, showThinkingCards: false);
      expect(shows('这是最终回答'), findsOneWidget);
      expect(find.textContaining('思考了'), findsNothing);
      expect(find.textContaining('深度思考'), findsNothing);
      expect(shows('先想一想'), findsNothing);
    });

    testWidgets('打开后默认折叠成一行“思考了 N 秒”：点一下展开，再点折叠', (tester) async {
      await pumpMessage(tester, showThinkingCards: true);
      expect(shows('这是最终回答'), findsOneWidget);
      // 折叠成一行：只显示耗时，不显示“深度思考”前缀，也不显示思考内容
      expect(find.text('思考了 5 秒'), findsOneWidget);
      expect(find.text('深度思考'), findsNothing);
      expect(shows('先想一想'), findsNothing);

      await tester.tap(find.text('思考了 5 秒'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(shows('先想一想'), findsOneWidget);
      expect(find.textContaining('深度思考'), findsOneWidget);
      expect(shows('这是最终回答'), findsOneWidget);

      await tester.tap(find.textContaining('深度思考'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(shows('先想一想'), findsNothing);
      expect(find.text('思考了 5 秒'), findsOneWidget);
    });
  });
}
