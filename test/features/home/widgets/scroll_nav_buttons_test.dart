// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-24. See MODIFICATIONS.md.
import 'dart:ui' show PointerDeviceKind;

import 'package:Kelivo/features/home/widgets/scroll_nav_buttons.dart';
import 'package:Kelivo/icons/lucide_adapter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'two model shortcuts sit above navigation and handle their own taps',
    (tester) async {
      var selected = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ScrollNavButtonsPanel(
              visible: true,
              modelButtons: [
                for (final index in [0, 1])
                  InkWell(
                    key: ValueKey('model-$index'),
                    onTap: () => selected = index,
                  ),
              ],
              onScrollToTop: () {},
              onPreviousMessage: () {},
              onNextMessage: () {},
              onScrollToBottom: () {},
            ),
          ),
        ),
      );
      final second = find.byKey(const ValueKey('model-1'));
      expect(
        tester.getBottomLeft(second).dy,
        lessThan(tester.getTopLeft(find.byIcon(Lucide.ChevronsUp)).dy),
      );
      await tester.tap(second);
      expect(selected, 1);
      await tester.tap(find.byKey(const ValueKey('model-0')));
      expect(selected, 0);
    },
  );

  testWidgets('existing bottom navigation invokes the explicit latest action', (
    tester,
  ) async {
    var bottomTaps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ScrollNavButtonsPanel(
            visible: true,
            onScrollToTop: () {},
            onPreviousMessage: () {},
            onNextMessage: () {},
            onScrollToBottom: () => bottomTaps++,
          ),
        ),
      ),
    );

    expect(find.byIcon(Lucide.ChevronsDown), findsOneWidget);
    await tester.tap(find.byIcon(Lucide.ChevronsDown));
    expect(bottomTaps, 1);
  });

  testWidgets('desktop hover hot zone reveals hidden navigation buttons', (
    tester,
  ) async {
    var hovered = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              ScrollNavButtonsPanel(
                visible: hovered,
                hoverEnabled: true,
                onHoverChanged: (value) {
                  hovered = value;
                },
                onScrollToTop: () {},
                onPreviousMessage: () {},
                onNextMessage: () {},
                onScrollToBottom: () {},
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.byIcon(Lucide.ChevronsDown), findsOneWidget);
    expect(
      tester
          .widget<AnimatedOpacity>(find.byType(AnimatedOpacity).first)
          .opacity,
      0,
    );

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer();
    addTearDown(gesture.removePointer);
    await gesture.moveTo(tester.getCenter(find.byKey(scrollNavHoverRegionKey)));
    await tester.pump();

    expect(hovered, isTrue);
  });
}
