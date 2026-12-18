// 一条消息最多带几张图片，以及超出时怎么收、怎么提示。
//
// 所有往输入栏加图片的入口都算：相册（多选）、拍照、“文件”里选到的图片、粘贴、
// 键盘插图、从别的应用分享进来的。统一在 ChatInputBarController.addImages / enqueueImages
// 和输入栏自己的 _addImages / _enqueueImages 里收；发送前再核对一次。
// 上限只在这里改。
import 'dart:io';
import 'dart:math' as math;

abstract final class AipImageLimit {
  /// 一条消息最多带几张图片。
  static const int maxPerMessage = 9;

  /// 输入栏里已经有 [current] 张时，还能再加几张。
  static int slotsLeft(int current) =>
      math.max(0, maxPerMessage - math.max(0, current));

  /// 已有 [current] 张、这次选了 [picked] 张：实际收下前几张。
  static int accepted(int current, int picked) =>
      math.min(math.max(0, picked), slotsLeft(current));

  /// 已经满了、不能再加时的提示。
  static const String fullMessage = '一条消息最多带 $maxPerMessage 张图片，先删掉几张再添加';

  /// 这次选的超出了、只收下前 [kept] 张时的提示。
  static String trimmedMessage(int kept) =>
      '一条消息最多带 $maxPerMessage 张图片，已添加前 $kept 张';

  /// 发送时发现输入栏里已经超过上限（[count] 张）时的提示。
  static String overMessage(int count) =>
      '这条消息有 $count 张图片，最多只能带 $maxPerMessage 张，请先删掉几张再发送';

  /// 没收下的临时文件（粘贴、分享时落在缓存里的）顺手删掉，免得越积越多。
  static void discardTemporary(Iterable<String> paths) {
    for (final path in paths) {
      File(path).delete().catchError((Object _) => File(path));
    }
  }
}
