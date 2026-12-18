import 'dart:io';
import 'dart:ui' as ui;

import 'package:Kelivo/aip/aip_logo.dart';
import 'package:Kelivo/aip/aip_logo_data.dart';
import 'package:Kelivo/aip/pages/aip_login_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

/// 设了环境变量 AIP_SHOT_DIR 时把渲染结果存成 PNG（给人看的；不设就只做断言）。
Future<void> _shot(WidgetTester tester, Finder boundary, String name) async {
  final dir = Platform.environment['AIP_SHOT_DIR'];
  if (dir == null || dir.isEmpty) return;
  final ro = tester.renderObject<RenderRepaintBoundary>(boundary);
  await tester.runAsync(() async {
    final image = await ro.toImage(pixelRatio: 3.5);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    File('$dir/$name').writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

Widget _host(Widget child, {Brightness brightness = Brightness.light}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(brightness: brightness),
    home: Scaffold(
      backgroundColor: brightness == Brightness.dark
          ? Colors.black
          : Colors.white,
      body: Center(
        child: RepaintBoundary(
          key: const ValueKey('shot'),
          child: ColoredBox(
            color: brightness == Brightness.dark ? Colors.black : Colors.white,
            child: Padding(padding: const EdgeInsets.all(64), child: child),
          ),
        ),
      ),
    ),
  );
}

void main() {
  test('生成的数据前后对得上', () {
    final n = kAipRingPolys.length;
    expect(n, greaterThan(20));
    expect(kAipRingGradLines.length, n);
    expect(kAipRingGradStops.length, n);
    expect(kAipRingGradColors.length, n);
    expect(kAipRingArcs.length, n);
    for (var i = 0; i < n; i++) {
      expect(kAipRingPolys[i].length.isEven, isTrue);
      expect(kAipRingPolys[i].length, greaterThanOrEqualTo(8));
      expect(kAipRingGradStops[i].length, kAipRingGradColors[i].length);
      expect(kAipRingGradStops[i].first, 0);
      expect(kAipRingGradStops[i].last, 1);
      // 色标位置必须递增，否则渐变着色器会拒绝
      for (var k = 1; k < kAipRingGradStops[i].length; k++) {
        expect(
          kAipRingGradStops[i][k],
          greaterThan(kAipRingGradStops[i][k - 1]),
        );
      }
    }
    expect(kAipRingSpine.length % 3, 0);
    // 所有顶点都在标志范围附近（没有飞出去的点）
    for (final poly in [...kAipRingPolys, kAipSparkPoly, ...kAipKnotPolys]) {
      for (var i = 0; i < poly.length; i += 2) {
        expect(poly[i], inInclusiveRange(kAipLogoLeft - 8, kAipLogoRight + 8));
        expect(
          poly[i + 1],
          inInclusiveRange(kAipLogoTop - 8, kAipLogoBottom + 8),
        );
      }
    }
  });

  testWidgets('静态标志能画出来（浅色 / 深色）', (tester) async {
    await tester.pumpWidget(_host(const AipLogo(width: 288)));
    expect(tester.takeException(), isNull);
    final box = tester.getSize(find.byType(AipLogo));
    expect(box.width, 288);
    expect(box.height, closeTo(288 / kAipLogoAspect, 0.01));
    await _shot(tester, find.byKey(const ValueKey('shot')), 'logo-light.png');

    await tester.pumpWidget(
      _host(const AipLogo(width: 288), brightness: Brightness.dark),
    );
    await tester.pumpAndSettle(); // 主题切换有过渡动画
    expect(tester.takeException(), isNull);
    await _shot(tester, find.byKey(const ValueKey('shot')), 'logo-dark.png');
  });

  testWidgets('等待动画：高光在动；拿掉以后没有遗留的计时器', (tester) async {
    await tester.pumpWidget(_host(const AipLogoLoader(width: 288)));
    expect(tester.hasRunningAnimations, isTrue);
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
    await _shot(tester, find.byKey(const ValueKey('shot')), 'loader-1.png');
    await tester.pump(const Duration(milliseconds: 600));
    await _shot(tester, find.byKey(const ValueKey('shot')), 'loader-2.png');
    // 加载完成 = 这个组件被换掉：动画随之停止，不需要等它“放完”
    await tester.pumpWidget(_host(const SizedBox(width: 10, height: 10)));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('系统打开“移除动画”时不动', (tester) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: _host(const AipLogoLoader(width: 200)),
      ),
    );
    expect(tester.hasRunningAnimations, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('登录后进入主界面前的等待页用的是这个标志', (tester) async {
    await tester.pumpWidget(const AipEnteringApp());
    expect(find.byType(AipLogoLoader), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
