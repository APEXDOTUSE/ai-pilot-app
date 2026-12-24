// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-24. See MODIFICATIONS.md.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/providers/tts_provider.dart';
import 'package:Kelivo/core/providers/user_provider.dart';
import 'package:Kelivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Kelivo/features/chat/widgets/chat_surface.dart';
import 'package:Kelivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Kelivo/features/home/services/tool_approval_service.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/theme/chat_bubble_style.dart';
import 'package:Kelivo/features/chat/widgets/frosted/frosted_surface.dart';

import '../../../support/business_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('frosted overrides apply radius, blur and text color', (
    tester,
  ) async {
    final harness = await createBusinessTestHarness(
      initial: {'display_chat_message_background_style_v1': 'frosted'},
    );
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    await settings.setEnableAssistantMarkdown(false);
    await settings.setChatBubbleStyleOverrides(
      const ChatBubbleStyleOverrides(
        cornerRadius: 4,
        blurSigma: 3,
        textArgbLight: 0xFF224466,
      ),
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider(
            create: (_) =>
                TtsProvider(preferences: createBusinessTestPreferences()),
          ),
          ChangeNotifierProvider(create: (_) => ToolApprovalService()),
          ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ChatMessageWidget(
              message: ChatMessage(
                role: 'assistant',
                content: 'Plain override text',
                conversationId: 'conversation-overrides',
              ),
              showModelIcon: false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final surface = tester.widget<FrostedSurface>(find.byType(FrostedSurface));
    expect(surface.style.radius, 4);
    expect(surface.style.blurSigma, 3);
    expect(
      tester.widget<Text>(find.text('Plain override text')).style?.color,
      const Color(0xFF224466),
    );
  });

  testWidgets('plain translation text uses the override color', (tester) async {
    final harness = await createBusinessTestHarness(
      initial: {'display_chat_message_background_style_v1': 'solid'},
    );
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    await settings.setEnableAssistantMarkdown(false);
    await settings.setChatBubbleStyleOverrides(
      const ChatBubbleStyleOverrides(textArgbLight: 0xFF224466),
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider(
            create: (_) =>
                TtsProvider(preferences: createBusinessTestPreferences()),
          ),
          ChangeNotifierProvider(create: (_) => ToolApprovalService()),
          ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ChatMessageWidget(
              message: ChatMessage(
                role: 'assistant',
                content: 'Answer',
                translation: 'Translated answer',
                conversationId: 'conversation-translation-overrides',
              ),
              showModelIcon: false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      tester.widget<Text>(find.text('Translated answer')).style?.color,
      const Color(0xFF224466),
    );
  });

  testWidgets('bare markdown replies retain the custom text color', (
    tester,
  ) async {
    final harness = await createBusinessTestHarness(
      initial: {'display_chat_message_background_style_v1': 'solid'},
    );
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    await settings.setAssistantBubbleSplitParagraphs(true);
    await settings.setChatBubbleStyleOverrides(
      const ChatBubbleStyleOverrides(textArgbLight: 0xFF224466),
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider(
            create: (_) =>
                TtsProvider(preferences: createBusinessTestPreferences()),
          ),
          ChangeNotifierProvider(create: (_) => ToolApprovalService()),
          ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ChatMessageWidget(
              message: ChatMessage(
                role: 'assistant',
                content: '# Custom heading\n\nBody copy.\n\nAnother paragraph.',
                conversationId: 'conversation-heading-overrides',
              ),
              showModelIcon: false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    RenderParagraph heading() => find
        .byType(RichText)
        .evaluate()
        .map((element) => element.renderObject)
        .whereType<RenderParagraph>()
        .firstWhere(
          (paragraph) =>
              paragraph.text.toPlainText().contains('Custom heading'),
        );
    final sections = find.byType(SelectionArea);
    expect(sections, findsNWidgets(2));
    final withBubble = tester.getTopLeft(sections.first).dx;
    expect(heading().text.style?.color, const Color(0xFF224466));

    await settings.setShowAssistantBodyBubble(false);
    await tester.pump();
    expect(sections, findsOneWidget);
    expect(tester.getTopLeft(sections).dx, lessThan(withBubble));
    expect(heading().text.style?.color, const Color(0xFF224466));
  });

  testWidgets(
    'user and assistant frosted overrides can differ in radius and text color',
    (tester) async {
      final harness = await createBusinessTestHarness(
        initial: {'display_chat_message_background_style_v1': 'frosted'},
      );
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      await settings.setEnableAssistantMarkdown(false);
      await settings.setEnableUserMarkdown(false);
      await settings.setChatBubbleStyleOverridesFor(
        ChatBubbleStyleTarget.assistant,
        const ChatBubbleStyleOverrides(
          cornerRadius: 4,
          textArgbLight: 0xFF224466,
        ),
      );
      await settings.setChatBubbleStyleOverridesFor(
        ChatBubbleStyleTarget.user,
        const ChatBubbleStyleOverrides(
          cornerRadius: 20,
          textArgbLight: 0xFFAA2200,
        ),
      );

      const userId = 'user-role-overrides';
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider(
              create: (_) =>
                  TtsProvider(preferences: createBusinessTestPreferences()),
            ),
            ChangeNotifierProvider(
              create: (_) =>
                  UserProvider(preferences: createBusinessTestPreferences()),
            ),
            ChangeNotifierProvider(create: (_) => ToolApprovalService()),
            ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
          ],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Column(
                children: [
                  ChatMessageWidget(
                    message: ChatMessage(
                      id: userId,
                      role: 'user',
                      content: 'User override text',
                      conversationId: 'conversation-role-overrides',
                    ),
                    showUserAvatar: false,
                    showModelIcon: false,
                  ),
                  ChatMessageWidget(
                    message: ChatMessage(
                      role: 'assistant',
                      content: 'Assistant override text',
                      conversationId: 'conversation-role-overrides',
                    ),
                    showModelIcon: false,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final userBubble = find.descendant(
        of: find.byKey(const ValueKey('user-message-text-bubble:$userId')),
        matching: find.byType(FrostedSurface),
      );
      final assistantText = find.text('Assistant override text');
      final assistantBubble = find.ancestor(
        of: assistantText,
        matching: find.byType(FrostedSurface),
      );
      final userSurface = tester.widget<FrostedSurface>(userBubble);
      final assistantSurface = tester.widget<FrostedSurface>(assistantBubble);

      expect(userSurface.isUser, isTrue);
      expect(assistantSurface.isUser, isFalse);
      expect(userSurface.style.radius, 20);
      expect(assistantSurface.style.radius, 4);
      expect(
        tester.widget<Text>(find.text('User override text')).style?.color,
        const Color(0xFFAA2200),
      );
      expect(
        tester.widget<Text>(assistantText).style?.color,
        const Color(0xFF224466),
      );

      await settings.setShowAssistantBodyBubble(false);
      await tester.pump();
      expect(userBubble, findsOneWidget);
      expect(assistantBubble, findsNothing);
      expect(
        tester.widget<Text>(assistantText).style?.color,
        const Color(0xFF224466),
      );
    },
  );

  testWidgets(
    '0.2.12 用户气泡默认底色和按住说话识别气泡同源（chatSentBubbleColors：浅色主色 8% 叠页面底色）',
    (tester) async {
      final harness = await createBusinessTestHarness();
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      await settings.setEnableAssistantMarkdown(false);
      await settings.setEnableUserMarkdown(false);
      const userId = 'user-default-sent-color';
      Color? expected;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider(
              create: (_) =>
                  TtsProvider(preferences: createBusinessTestPreferences()),
            ),
            ChangeNotifierProvider(
              create: (_) =>
                  UserProvider(preferences: createBusinessTestPreferences()),
            ),
            ChangeNotifierProvider(create: (_) => ToolApprovalService()),
            ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
          ],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  expected = chatSentBubbleColors(context).background;
                  return ChatMessageWidget(
                    message: ChatMessage(
                      id: userId,
                      role: 'user',
                      content: 'User default bubble',
                      conversationId: 'conversation-default-sent-color',
                    ),
                    showUserAvatar: false,
                    showModelIcon: false,
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final boxes = find.descendant(
        of: find.byKey(const ValueKey('user-message-text-bubble:$userId')),
        matching: find.byType(DecoratedBox),
      );
      BoxDecoration? deco;
      for (final b in tester.widgetList<DecoratedBox>(boxes)) {
        final d = b.decoration;
        if (d is BoxDecoration && d.color != null) deco = d;
      }
      final ctx = tester.element(find.byType(ChatMessageWidget));
      final cs = Theme.of(ctx).colorScheme;
      expect(
        expected,
        Color.alphaBlend(cs.primary.withValues(alpha: .08), cs.surface),
      );
      expect(
        deco?.color,
        expected,
        reason: '聊天里的用户气泡底色 = chatSentBubbleColors（识别气泡也调它，两边不会再有 12/255 的色差）',
      );
      expect(deco?.color?.a, 1.0, reason: '叠在页面底色上，不透明');
    },
  );

  testWidgets(
    '0.2.14 发送消息气泡正文和按住说话识别气泡同一份字体（chatSentBubbleTextStyle：移动端 15.5sp、常规字重 w400；用户 Markdown 开 / 关都一样）',
    (tester) async {
      for (final markdown in [false, true]) {
        final harness = await createBusinessTestHarness();
        final settings = SettingsProvider(harness.preferences);
        await settings.loaded;
        await settings.setEnableAssistantMarkdown(false);
        await settings.setEnableUserMarkdown(markdown);
        const userId = 'user-sent-bubble-font';
        const content = '语音输入字体';
        TextStyle? sentStyle;
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<SettingsProvider>.value(value: settings),
              ChangeNotifierProvider(
                create: (_) =>
                    TtsProvider(preferences: createBusinessTestPreferences()),
              ),
              ChangeNotifierProvider(
                create: (_) =>
                    UserProvider(preferences: createBusinessTestPreferences()),
              ),
              ChangeNotifierProvider(create: (_) => ToolApprovalService()),
              ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
            ],
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Builder(
                  builder: (context) {
                    sentStyle = chatSentBubbleTextStyle(context);
                    return ChatMessageWidget(
                      message: ChatMessage(
                        id: userId,
                        role: 'user',
                        content: content,
                        conversationId: 'conversation-sent-font-$markdown',
                      ),
                      showUserAvatar: false,
                      showModelIcon: false,
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(sentStyle, isNotNull);
        // 发送消息气泡正文最终生效的字体：渲染树里的 RenderParagraph 样式再叠一层
        // DefaultTextStyle。普通文本是 Text.rich（RenderParagraph 就是 RichText 的），
        // Markdown 路径由 markstream 的 NativeParagraphRun 直接持有 RenderParagraph（不在
        // widget 树里），所以统一从 render object 树里找。
        final bubble = find.byKey(
          const ValueKey('user-message-text-bubble:$userId'),
        );
        final paragraphs = <RenderParagraph>[];
        void collect(RenderObject ro) {
          if (ro is RenderParagraph) paragraphs.add(ro);
          ro.visitChildren(collect);
        }

        collect(tester.renderObject(bubble));
        final paragraph = paragraphs.firstWhere(
          (p) => p.text.toPlainText().contains(content),
        );
        final effective = DefaultTextStyle.of(
          tester.element(bubble),
        ).style.merge(paragraph.text.style);
        expect(
          effective.fontWeight,
          FontWeight.w400,
          reason: '发送消息气泡正文是常规字重（markdown=$markdown）',
        );
        expect(
          effective.fontSize,
          15.5,
          reason: '发送消息气泡正文字号 15.5sp（markdown=$markdown）',
        );
        // 识别气泡正文（chat_input_bar.dart 里 _HoldToTalkPanelState 的 textStyle）直接调
        // chatSentBubbleTextStyle(context)，所以这里相等就代表两边字重 / 字号一致。
        expect(
          sentStyle!.fontWeight,
          effective.fontWeight,
          reason: '识别气泡字重 = 发送消息气泡字重（markdown=$markdown）',
        );
        expect(
          sentStyle!.fontSize,
          effective.fontSize,
          reason: '识别气泡字号 = 发送消息气泡字号（markdown=$markdown）',
        );
        if (!markdown) {
          expect(effective.height, 1.4);
          expect(sentStyle!.height, 1.4);
        }
      }
    },
  );
}
