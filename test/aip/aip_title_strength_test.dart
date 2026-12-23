// 0.2.10：标题栏「模型名 · 强度 ▾」+ 点开面板下半的思考强度（关 / 低 / 中 / 高，带一句说明）。
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/aip/gateway_api.dart';
import 'package:Kelivo/aip/pages/aip_reasoning_strength_footer.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/reasoning/reasoning_selection.dart';
import 'package:Kelivo/features/home/pages/home_mobile_layout.dart';
import 'package:Kelivo/features/model/widgets/model_select_sheet.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

const _claudeKey = 'sk-claude-0123456789abcdef';
const _claudeModels = [
  'claude-opus-5-5',
  'claude-sonnet-5-5',
  'claude-haiku-5-5',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('标题栏「模型名 · 强度 ▾」', () {
    testWidgets('有强度时显示“模型名 · 强度 ▾”，点一下触发 onSelectModel', (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AipTitleModelLabel(
              modelDisplay: 'Claude Opus 5.5',
              providerName: 'Claude',
              modelStrengthLabel: 'Claude Opus 5.5 · 高',
              onTap: () => taps++,
              color: Colors.black54,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Claude Opus 5.5 · 高 ▾'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('aip-title-model')));
      expect(taps, 1);
    });

    testWidgets('0.2.14 模型标签点击无方形高亮：浅色 / 深色都是圆角胶囊反馈，命中区 ≥ 32 高 ≥ 44 宽', (
      tester,
    ) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        var taps = 0;
        final scheme = ThemeData(brightness: brightness).colorScheme;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: Center(
                child: AipTitleModelLabel(
                  modelDisplay: 'Claude Opus 5.5',
                  providerName: 'Claude',
                  modelStrengthLabel: 'Claude Opus 5.5 · 高',
                  onTap: () => taps++,
                  color: scheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));
        final model = find.byKey(const ValueKey('aip-title-model'));
        expect(find.text('Claude Opus 5.5 · 高 ▾'), findsOneWidget);
        final size = tester.getSize(model);
        expect(size.height, greaterThanOrEqualTo(32), reason: '$brightness');
        expect(size.width, greaterThanOrEqualTo(44), reason: '$brightness');
        // 没有 InkWell / InkResponse（方形高亮）
        expect(
          find.descendant(of: model, matching: find.byType(InkWell)),
          findsNothing,
          reason: '$brightness',
        );
        expect(
          find.descendant(of: model, matching: find.byType(InkResponse)),
          findsNothing,
          reason: '$brightness',
        );
        // 按下：圆角胶囊的淡色反馈；两种主题都正常
        final gesture = await tester.startGesture(
          tester.getCenter(find.text('Claude Opus 5.5 · 高 ▾')),
        );
        await tester.pump(const Duration(milliseconds: 80));
        final pill = find.descendant(
          of: model,
          matching: find.byType(AnimatedContainer),
        );
        expect(pill, findsOneWidget, reason: '$brightness');
        final deco =
            tester.widget<AnimatedContainer>(pill).decoration as BoxDecoration?;
        expect(deco?.color, isNotNull, reason: '$brightness');
        expect(deco!.color!.a, greaterThan(0), reason: '$brightness');
        final br = deco.borderRadius as BorderRadius?;
        expect(br, isNotNull, reason: '$brightness');
        expect(br!.topLeft.x, greaterThanOrEqualTo(16), reason: '$brightness');
        await gesture.up();
        await tester.pumpAndSettle();
        expect(taps, 1, reason: '$brightness');
      }
    });

    testWidgets('没有强度（模型不支持推理）时沿用原来的“模型名 (服务商)”', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AipTitleModelLabel(
              modelDisplay: 'Claude Opus 5.5',
              providerName: 'Claude',
              onTap: () {},
              color: Colors.black54,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Claude Opus 5.5 (Claude)'), findsOneWidget);
      expect(find.textContaining('▾'), findsNothing);
    });
  });

  group('思考强度一栏（面板下半）', () {
    // 面板在手机上才是底部面板（桌面平台走另一套对话框）；平台覆盖要在用例体内复位。
    Future<void> asAndroid(Future<void> Function() body) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await body();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }

    Future<
      ({
        SettingsProvider settings,
        AssistantProvider assistants,
      })
    >
    setUpStrength(
      WidgetTester tester, {
      required Widget Function() footer,
      bool openSheet = false,
      void Function(ModelSelection?)? onPicked,
    }) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final gw = FakeGateway();
      gw.keyModels[_claudeKey] = _claudeModels;
      late SettingsProvider settings;
      await tester.runAsync(() async {
        final session = AipSession(
          store: MemoryAipSecureStore(),
          api: GatewayApi(client: gw.client()),
        );
        await session.loginWithKeys([_claudeKey]);
        AipSession.instance = session;
        settings = SettingsProvider(createBusinessTestPreferences());
        await settings.loaded;
        await settings.setAipModels('Claude', _claudeModels);
        await settings.setCurrentModel('Claude', 'claude-opus-5-5');
      });
      addTearDown(settings.dispose);
      final assistants = AssistantProvider(
        preferences: createBusinessTestPreferences(),
      );
      addTearDown(assistants.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider<AssistantProvider>.value(value: assistants),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => openSheet
                    ? Center(
                        child: TextButton(
                          key: const ValueKey('open'),
                          onPressed: () async {
                            final result = await showModelSelector(
                              context,
                              initialProviderKey: 'Claude',
                              initialModelId: 'claude-opus-5-5',
                              aipFooter: footer(),
                            );
                            onPicked?.call(result);
                          },
                          child: const Text('打开'),
                        ),
                      )
                    : Align(alignment: Alignment.bottomCenter, child: footer()),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      return (settings: settings, assistants: assistants);
    }

    testWidgets('一排 关 / 低 / 中 / 高 / 极高（这个模型支持的全部档位），下面有一句说明', (tester) async {
      await setUpStrength(
        tester,
        footer: () => const AipReasoningStrengthFooter(
          providerKey: 'Claude',
          modelId: 'claude-opus-5-5',
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('aip-strength-footer')), findsOneWidget);
      expect(find.text('思考强度'), findsOneWidget);
      for (final name in ['off', 'low', 'medium', 'high', 'xhigh']) {
        expect(find.byKey(ValueKey('aip-strength-$name')), findsOneWidget);
      }
      expect(find.text('关闭'), findsOneWidget);
      expect(find.text('低'), findsOneWidget);
      expect(find.text('中'), findsOneWidget);
      expect(find.text('高'), findsOneWidget);
      expect(find.text('极高'), findsOneWidget);
      // 默认是“极高”，说明写的是极高那一句
      final desc = tester.widget<Text>(
        find.byKey(const ValueKey('aip-strength-desc')),
      );
      expect(desc.data, contains('很高推理深度'));
    });

    testWidgets('点一档就记住，并把面板收起', (tester) async {
      await asAndroid(() async {
        final p = await setUpStrength(
          tester,
          openSheet: true,
          footer: () => const AipReasoningStrengthFooter(
            providerKey: 'Claude',
            modelId: 'claude-opus-5-5',
          ),
        );
        await tester.tap(find.byKey(const ValueKey('open')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byKey(const ValueKey('aip-strength-footer')), findsOneWidget);
        // 上半还是模型列表（当前模型那一行在）
        expect(
          find.byKey(const ValueKey('aip-model-Claude::claude-opus-5-5')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('aip-strength-low')));
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));

        // 选完面板收起，选择记住了（这个模型生效档位变成“低”）
        expect(find.byKey(const ValueKey('aip-strength-footer')), findsNothing);
        final config = p.settings.getProviderConfig('Claude');
        final resolved = effectiveReasoning(
          settings: p.settings,
          config: config,
          modelId: 'claude-opus-5-5',
          assistant: p.assistants.currentAssistant,
        );
        expect(resolved.effective.name, 'low');
      });
    });

    testWidgets('选到“低”之后再打开，“极高”仍在，能选回极高', (tester) async {
      await asAndroid(() async {
        final p = await setUpStrength(
          tester,
          openSheet: true,
          footer: () => const AipReasoningStrengthFooter(
            providerKey: 'Claude',
            modelId: 'claude-opus-5-5',
          ),
        );
        Future<void> open() async {
          await tester.tap(find.byKey(const ValueKey('open')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump(const Duration(milliseconds: 400));
        }

        Future<void> pick(String name) async {
          await tester.tap(find.byKey(ValueKey('aip-strength-$name')));
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump(const Duration(milliseconds: 400));
        }

        await open();
        await pick('low');
        expect(find.byKey(const ValueKey('aip-strength-footer')), findsNothing);

        await open();
        // “极高”还在（不是只补当前档位）
        expect(find.byKey(const ValueKey('aip-strength-xhigh')), findsOneWidget);
        await pick('xhigh');

        final config = p.settings.getProviderConfig('Claude');
        final resolved = effectiveReasoning(
          settings: p.settings,
          config: config,
          modelId: 'claude-opus-5-5',
          assistant: p.assistants.currentAssistant,
        );
        expect(resolved.effective.name, 'xhigh');
      });
    });

    testWidgets('不支持推理的模型：写“此模型不支持推理”', (tester) async {
      final p = await setUpStrength(
        tester,
        footer: () => const AipReasoningStrengthFooter(
          providerKey: 'Claude',
          modelId: 'not-a-model',
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('aip-strength-unsupported')), findsOneWidget);
      expect(find.text('此模型不支持推理'), findsOneWidget);
      expect(p.settings.aipShowThinking, isFalse);
    });

    testWidgets('面板上半照常选模型：点一下模型就选中并收起，底部强度栏不挡住', (tester) async {
      await asAndroid(() async {
        ModelSelection? picked;
        final p = await setUpStrength(
          tester,
          footer: () => const AipReasoningStrengthFooter(
            providerKey: 'Claude',
            modelId: 'claude-opus-5-5',
          ),
          openSheet: true,
          onPicked: (result) => picked = result,
        );
        await tester.tap(find.byKey(const ValueKey('open')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byKey(const ValueKey('aip-strength-footer')), findsOneWidget);
        // 选 Sonnet 5.5
        final sonnet = find.byKey(
          const ValueKey('aip-model-Claude::claude-sonnet-5-5'),
        );
        await tester.ensureVisible(sonnet);
        await tester.pump();
        await tester.tap(sonnet);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byKey(const ValueKey('aip-strength-footer')), findsNothing);
        expect(picked, isNotNull);
        expect(picked!.providerKey, 'Claude');
        expect(picked!.modelId, 'claude-sonnet-5-5');
        expect(p.settings.aipShowThinking, isFalse);
      });
    });
  });
}
