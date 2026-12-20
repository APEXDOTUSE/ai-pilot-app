// AI Pilot（0.2.9）：思考卡片耗时文案——中文、不足 1 秒按 1 秒算。
import 'package:Kelivo/aip/aip_thinking.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('思考卡片耗时文案', () {
    test('还在思考：思考中 N 秒', () {
      expect(aipThinkingElapsedLabel(0, loading: true), '思考中 1 秒');
      expect(aipThinkingElapsedLabel(400, loading: true), '思考中 1 秒');
      expect(aipThinkingElapsedLabel(1000, loading: true), '思考中 1 秒');
      expect(aipThinkingElapsedLabel(1400, loading: true), '思考中 1 秒');
      expect(aipThinkingElapsedLabel(1600, loading: true), '思考中 2 秒');
      expect(aipThinkingElapsedLabel(3200, loading: true), '思考中 3 秒');
    });

    test('已结束：思考了 N 秒', () {
      expect(aipThinkingElapsedLabel(0, loading: false), '思考了 1 秒');
      expect(aipThinkingElapsedLabel(900, loading: false), '思考了 1 秒');
      expect(aipThinkingElapsedLabel(7100, loading: false), '思考了 7 秒');
      expect(aipThinkingElapsedLabel(12400, loading: false), '思考了 12 秒');
      expect(aipThinkingElapsedLabel(113200, loading: false), '思考了 113 秒');
    });

    test('不再出现英文单位或 0 秒', () {
      for (final ms in [0, 100, 999, 5000, 60000]) {
        for (final loading in [true, false]) {
          final label = aipThinkingElapsedLabel(ms, loading: loading);
          expect(label.contains('s)'), isFalse);
          expect(RegExp(r'(^|\s)0 秒').hasMatch(label), isFalse);
        }
      }
    });
  });
}
