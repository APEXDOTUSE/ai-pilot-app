// 看图页（0.2.4 问题 4 / 5）：生成的图片（data:image/png;base64，竖图 2:3）从聊天页点开后，
// 双指缩放在各种真机手势顺序下都要有效；横屏按屏幕 contain 铺满；放大后转屏，变换重置、图片居中。
import 'dart:convert';

import 'package:Kelivo/features/chat/pages/image_viewer_page.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_test/flutter_test.dart' as flutter_test;
import 'package:image/image.dart' as image_lib;

const _portrait = Size(411, 869);
const _landscape = Size(869, 411);
const _openKey = ValueKey('open-generated-image');

String _pngDataUrl(int width, int height) {
  final img = image_lib.Image(width: width, height: height);
  image_lib.fill(img, color: image_lib.ColorRgb8(200, 120, 40));
  return 'data:image/png;base64,${base64Encode(image_lib.encodePng(img))}';
}

/// 生成图片那条路给的来源：data URL 的 PNG。gpt-image 常见 1024x1536（2:3 竖图）和 1536x1024。
final _tallGenerated = _pngDataUrl(64, 96);
final _wideGenerated = _pngDataUrl(96, 64);

void _setView(
  WidgetTester tester,
  Size size, {
  double top = 24,
  double bottom = 0,
}) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.view.padding = FakeViewPadding(top: top, bottom: bottom);
  tester.view.viewPadding = FakeViewPadding(top: top, bottom: bottom);
}

/// 像聊天页那样：点一下图片，用看图页自己的 open()（透明路由 + 淡入）打开。
Future<void> _openFromChat(WidgetTester tester, List<String> images) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: GestureDetector(
              key: _openKey,
              behavior: HitTestBehavior.opaque,
              onTap: () => ImageViewerPage(images: images).open(context),
              child: const SizedBox(width: 200, height: 300),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(_openKey));
  await tester.pumpAndSettle();
}

TransformationController _ctrl(WidgetTester tester) => tester
    .widget<InteractiveViewer>(find.byType(InteractiveViewer).first)
    .transformationController!;

double _scale(WidgetTester tester) => _ctrl(tester).value.getMaxScaleOnAxis();

Rect _imageRect(WidgetTester tester) => tester.getRect(find.byType(Hero).first);

/// 两指张开放大。[stagger]：第二根手指晚几帧落下，先落的那根手指先动（真机上很常见）。
Future<void> _pinch(
  WidgetTester tester, {
  Offset? at,
  Offset firstDrift = Offset.zero,
  int steps = 5,
  bool settle = true,
}) async {
  final center = at ?? tester.getCenter(find.byType(InteractiveViewer).first);
  final first = await tester.startGesture(center + const Offset(-30, -30));
  await tester.pump(const Duration(milliseconds: 16));
  if (firstDrift != Offset.zero) {
    await first.moveBy(firstDrift);
    await tester.pump(const Duration(milliseconds: 16));
  }
  final second = await tester.startGesture(center + const Offset(30, 30));
  await tester.pump(const Duration(milliseconds: 16));
  for (var i = 0; i < steps; i++) {
    await first.moveBy(const Offset(-20, -20));
    await second.moveBy(const Offset(20, 20));
    await tester.pump(const Duration(milliseconds: 16));
  }
  await first.up();
  await second.up();
  if (settle) await tester.pumpAndSettle();
}

void main() {
  void testWidgets(String name, WidgetTesterCallback body) =>
      flutter_test.testWidgets(
        name,
        body,
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

  Future<void> resetView(WidgetTester tester) async {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    tester.view.resetPadding();
    tester.view.resetViewPadding();
  }

  testWidgets('生成的图片：两指同时落下，能放大', (tester) async {
    addTearDown(() => resetView(tester));
    _setView(tester, _portrait);
    await _openFromChat(tester, [_tallGenerated]);
    await _pinch(tester);
    expect(_scale(tester), greaterThan(1.3));
  });

  testWidgets('生成的图片：先落的手指往下 / 往旁边动了一点，第二根手指再落下，照样放大', (tester) async {
    addTearDown(() => resetView(tester));
    _setView(tester, _portrait);
    await _openFromChat(tester, [_tallGenerated]);
    for (final drift in const [Offset(0, 30), Offset(30, 0), Offset(0, -30)]) {
      _ctrl(tester).value = Matrix4.identity();
      await tester.pumpAndSettle();
      await _pinch(tester, firstDrift: drift);
      expect(_scale(tester), greaterThan(1.3), reason: 'drift $drift');
      expect(find.byType(ImageViewerPage), findsOneWidget);
    }
  });

  testWidgets('单击切换界面之后马上两指缩放，能放大；放大后再缩一次也有效', (tester) async {
    addTearDown(() => resetView(tester));
    _setView(tester, _portrait);
    await _openFromChat(tester, [_tallGenerated]);
    final center = tester.getCenter(find.byType(InteractiveViewer).first);
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 60));
    await _pinch(tester);
    final once = _scale(tester);
    expect(once, greaterThan(1.3));
    await _pinch(tester);
    expect(_scale(tester), greaterThan(once));
  });

  testWidgets('缩放途中系统栏隐藏（沉浸模式，安全区变化），继续缩放有效', (tester) async {
    addTearDown(() => resetView(tester));
    _setView(tester, _portrait);
    await _openFromChat(tester, [_tallGenerated]);
    final center = tester.getCenter(find.byType(InteractiveViewer).first);
    final first = await tester.startGesture(center + const Offset(-30, -30));
    final second = await tester.startGesture(center + const Offset(30, 30));
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 0; i < 3; i++) {
      await first.moveBy(const Offset(-20, -20));
      await second.moveBy(const Offset(20, 20));
      await tester.pump(const Duration(milliseconds: 16));
    }
    // 放大后看图页进沉浸模式，真机上随后会收到“状态栏没了”的新安全区
    _setView(tester, _portrait, top: 0);
    await tester.pump(const Duration(milliseconds: 16));
    final mid = _scale(tester);
    for (var i = 0; i < 3; i++) {
      await first.moveBy(const Offset(-20, -20));
      await second.moveBy(const Offset(20, 20));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(_scale(tester), greaterThan(mid));
  });

  testWidgets('横屏：宽图铺满屏宽、竖图铺满屏高（contain，不留上下 82 的边）', (tester) async {
    addTearDown(() => resetView(tester));
    _setView(tester, _landscape, top: 0);
    await _openFromChat(tester, [_wideGenerated]);
    final wide = _imageRect(tester);
    // 96:64 = 1.5，屏幕 869x411：按高 411 铺满 → 616.5 x 411
    expect(wide.height, moreOrLessEquals(411, epsilon: 0.5));
    expect(wide.center.dx, moreOrLessEquals(869 / 2, epsilon: 0.5));
  });

  testWidgets('竖屏点开 → 转横屏：图片按横屏重新铺满；放大后转回竖屏：变换重置、居中不偏', (tester) async {
    addTearDown(() => resetView(tester));
    _setView(tester, _portrait);
    await _openFromChat(tester, [_wideGenerated]);
    final portraitRect = _imageRect(tester);
    expect(portraitRect.width, moreOrLessEquals(411, epsilon: 0.5));

    // 真机转屏：先收到新尺寸（安全区还是旧的），下一帧才收到新的安全区
    tester.view.physicalSize = _landscape;
    await tester.pump();
    _setView(tester, _landscape, top: 0);
    await tester.pumpAndSettle();
    final landscapeRect = _imageRect(tester);
    expect(landscapeRect.height, moreOrLessEquals(411, epsilon: 0.5));
    expect(landscapeRect.center, const Offset(869 / 2, 411 / 2));

    await _pinch(tester);
    expect(_scale(tester), greaterThan(1.3));

    tester.view.physicalSize = _portrait;
    await tester.pump();
    _setView(tester, _portrait);
    await tester.pumpAndSettle();
    expect(_ctrl(tester).value, Matrix4.identity());
    final back = _imageRect(tester);
    expect(back.center.dx, moreOrLessEquals(411 / 2, epsilon: 0.5));
    expect(back.size, portraitRect.size);
    expect(back.center, portraitRect.center);

    // 转回来以后还能接着缩放
    await _pinch(tester);
    expect(_scale(tester), greaterThan(1.3));
  });

  testWidgets('转屏动画途中（尺寸一帧一帧变）手指还按着：松手后变换仍然重置、居中', (tester) async {
    addTearDown(() => resetView(tester));
    _setView(tester, _portrait);
    await _openFromChat(tester, [_tallGenerated]);
    final portraitRect = _imageRect(tester);
    final center = tester.getCenter(find.byType(InteractiveViewer).first);
    final first = await tester.startGesture(center + const Offset(-30, -30));
    final second = await tester.startGesture(center + const Offset(30, 30));
    for (var i = 0; i < 4; i++) {
      await first.moveBy(const Offset(-20, -20));
      await second.moveBy(const Offset(20, 20));
      await tester.pump(const Duration(milliseconds: 16));
    }
    _setView(tester, _landscape, top: 0);
    await tester.pump(const Duration(milliseconds: 16));
    await first.moveBy(const Offset(-10, 0));
    await second.moveBy(const Offset(10, 0));
    await tester.pump(const Duration(milliseconds: 16));
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    _setView(tester, _portrait);
    await tester.pumpAndSettle();
    expect(_ctrl(tester).value, Matrix4.identity());
    expect(_imageRect(tester).center, portraitRect.center);
  });

  testWidgets('放大后快速甩动（惯性还在滑）马上转屏：惯性不再改写变换，转完图片居中', (tester) async {
    addTearDown(() => resetView(tester));
    _setView(tester, _portrait);
    await _openFromChat(tester, [_tallGenerated]);
    final portraitRect = _imageRect(tester);
    await _pinch(tester);
    expect(_scale(tester), greaterThan(1.3));
    await tester.flingFrom(
      tester.getCenter(find.byType(InteractiveViewer).first),
      const Offset(-120, -80),
      2500,
    );
    await tester.pump(const Duration(milliseconds: 16));
    _setView(tester, _landscape, top: 0);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pumpAndSettle();
    expect(_ctrl(tester).value, Matrix4.identity());
    expect(_imageRect(tester).center, const Offset(869 / 2, 411 / 2));
    _setView(tester, _portrait);
    await tester.pumpAndSettle();
    expect(_ctrl(tester).value, Matrix4.identity());
    expect(_imageRect(tester).center, portraitRect.center);
  });
}
