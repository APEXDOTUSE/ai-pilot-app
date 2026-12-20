// 思考卡片（0.2.9）：耗时文案。
//
// 以前显示的是 “(7.1s)”“(0.0s)”“(113.2s)”——英文单位、长时间难读、不到 1 秒像出错。
// 现在统一成中文：“思考中 3 秒”（还在思考）/“思考了 12 秒”（已结束），不足 1 秒按 1 秒算。
String aipThinkingElapsedLabel(int ms, {required bool loading}) {
  final seconds = (ms / 1000).round();
  final s = seconds < 1 ? 1 : seconds;
  return loading ? '思考中 $s 秒' : '思考了 $s 秒';
}
