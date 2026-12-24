// 图片发给模型之前的最后一道处理，以及图片类报错的中文说明。
//
// 为什么要有：
//   - 上游接口对单张图片有大小上限（Anthropic 的文档：编码后 5～10 MB，随平台不同，
//     这里按最严的 5 MB 留余量），单张最大 8000×8000；一次请求里图片超过 20 张
//    （历史里重发的也算）时每张的尺寸上限更严（2000 像素）；整个请求体也有上限。
//     自家网关不是瓶颈：nginx 和 sub2api 对这些接口都放到 256 MB（2026-12-08 在服务器上查的）。
//   - 输入栏里的压缩默认不动带透明通道的 PNG 和 WebP，选了“原图”时什么都不压，
//     所以几张手机截图就可能把请求撑得很大。
//   - 历史消息里的图片每一轮都会重新发一遍，所以规则必须对同一个文件每次给出同样的结果，
//     不能只在“这一次图多”的时候才压。
//
// 规则（只在这里改）——对每一张要发出去的本地图片：
//   - 长边超过 [maxLongEdge]：缩到 [maxLongEdge] 以内；
//   - PNG / WebP / BMP 超过 [losslessSoftCap]：转成 JPEG；
//   - JPEG 超过 [jpegSoftCap]：重新压一遍；
//   - 任何格式超过 [hardCap]：一定处理，处理完还超就用更狠的一档再来一次；
//   - 其余原样发（小的 PNG 截图保持无损）。
//   - HEIC / HEIF（部分手机相机的默认格式，模型接口不认）：一律转成 JPEG。这一种要靠系统的
//     解码器（dart:ui），只在手机上做得到；**没有在真机上验证过**，解不开时原样发。
// 处理结果放在缓存目录里（按 路径 + 大小 + 修改时间 记），原图不动，界面上看到的也还是原图。
// 做不了的（解不开的格式）原样发，由后面的本地预检和上游决定。
//
// 这之后还有上游自带的“本地预检”（lib/core/models/request_budget.dart：单张 5 MiB、
// 图片合计 20 MiB、最多 24 张、请求体 28 MiB；历史图片超出时自动不带旧的），
// 仍然超出就不发并告诉用户。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:image/image.dart' as img;

import '../utils/image_compressor.dart';

enum AipImageFormat { jpeg, png, gif, webp, bmp, heic, other }

class AipImageInfo {
  const AipImageInfo(this.format, this.width, this.height);
  final AipImageFormat format;
  final int? width;
  final int? height;
  int? get longEdge => width == null || height == null
      ? null
      : (width! > height! ? width : height);
}

abstract final class AipImageWire {
  /// 发出去的图片长边上限（像素）。
  static const int maxLongEdge = 2000;

  /// PNG / WebP / BMP 超过这个大小就转 JPEG。
  static const int losslessSoftCap = 600 * 1024;

  /// JPEG 超过这个大小就重新压。
  static const int jpegSoftCap = 1536 * 1024;

  /// 单张图片（未编码）的硬上限：编码后约 4.7 MB，留在上游 5 MB 之内。
  static const int hardCap = 3500 * 1024;

  static const ImageCompressConfig _normal = ImageCompressConfig(
    enabled: true,
    quality: 85,
    maxLongEdge: maxLongEdge,
    includeTransparent: true,
  );
  static const ImageCompressConfig _strong = ImageCompressConfig(
    enabled: true,
    quality: 70,
    maxLongEdge: 1568,
    includeTransparent: true,
  );

  /// 认格式、读宽高（只看文件头，不解码）。
  static AipImageInfo inspect(Uint8List head) {
    int u16(int i) => (head[i] << 8) | head[i + 1];
    int u32(int i) =>
        (head[i] << 24) |
        (head[i + 1] << 16) |
        (head[i + 2] << 8) |
        head[i + 3];
    final n = head.length;
    if (n >= 3 && head[0] == 0xff && head[1] == 0xd8 && head[2] == 0xff) {
      // JPEG：顺着段找 SOF
      var i = 2;
      while (i + 9 < n) {
        if (head[i] != 0xff) {
          i++;
          continue;
        }
        final marker = head[i + 1];
        if (marker == 0xff) {
          i++;
          continue;
        }
        if (marker == 0xd8 || (marker >= 0xd0 && marker <= 0xd7)) {
          i += 2;
          continue;
        }
        final length = u16(i + 2);
        final sof =
            marker >= 0xc0 &&
            marker <= 0xcf &&
            marker != 0xc4 &&
            marker != 0xc8 &&
            marker != 0xcc;
        if (sof) {
          return AipImageInfo(AipImageFormat.jpeg, u16(i + 7), u16(i + 5));
        }
        if (marker == 0xda || length < 2) break;
        i += 2 + length;
      }
      return const AipImageInfo(AipImageFormat.jpeg, null, null);
    }
    if (n >= 24 &&
        head[0] == 0x89 &&
        head[1] == 0x50 &&
        head[2] == 0x4e &&
        head[3] == 0x47) {
      return AipImageInfo(AipImageFormat.png, u32(16), u32(20));
    }
    if (n >= 6 && head[0] == 0x47 && head[1] == 0x49 && head[2] == 0x46) {
      return AipImageInfo(
        AipImageFormat.gif,
        n >= 10 ? head[6] | (head[7] << 8) : null,
        n >= 10 ? head[8] | (head[9] << 8) : null,
      );
    }
    if (n >= 12 &&
        ascii.decode(head.sublist(0, 4), allowInvalid: true) == 'RIFF' &&
        ascii.decode(head.sublist(8, 12), allowInvalid: true) == 'WEBP') {
      return const AipImageInfo(AipImageFormat.webp, null, null);
    }
    if (n >= 2 && head[0] == 0x42 && head[1] == 0x4d) {
      return const AipImageInfo(AipImageFormat.bmp, null, null);
    }
    if (n >= 12 &&
        ascii.decode(head.sublist(4, 8), allowInvalid: true) == 'ftyp') {
      final brand = ascii.decode(head.sublist(8, 12), allowInvalid: true);
      if (const {
        'heic',
        'heix',
        'hevc',
        'mif1',
        'msf1',
        'heif',
      }.contains(brand)) {
        return const AipImageInfo(AipImageFormat.heic, null, null);
      }
    }
    return const AipImageInfo(AipImageFormat.other, null, null);
  }

  /// 这张图发出去之前要不要处理。
  static bool needsWork(AipImageInfo info, int bytes) {
    if (info.format == AipImageFormat.other) return false;
    // HEIC 模型接口不认，不管大小都要转
    if (info.format == AipImageFormat.heic) return true;
    if (bytes > hardCap) return true;
    final edge = info.longEdge;
    if (edge != null && edge > maxLongEdge) return true;
    return switch (info.format) {
      AipImageFormat.jpeg => bytes > jpegSoftCap,
      AipImageFormat.png ||
      AipImageFormat.webp ||
      AipImageFormat.bmp => bytes > losslessSoftCap,
      // 动图只在超过硬上限时处理（会变成静止的第一帧）
      AipImageFormat.gif ||
      AipImageFormat.heic ||
      AipImageFormat.other => false,
    };
  }

  static Directory? _cacheDir;
  static bool _pruned = false;

  /// 仅测试用：换一个缓存目录。
  static set debugCacheDir(Directory? dir) => _cacheDir = dir;

  static Future<Directory> _cache() async {
    final dir =
        _cacheDir ?? Directory('${Directory.systemTemp.path}/aip-wire-images');
    _cacheDir = dir;
    if (!await dir.exists()) await dir.create(recursive: true);
    if (!_pruned) {
      _pruned = true;
      // 两周没用过的处理结果顺手清掉（不等它）
      final cutoff = DateTime.now().subtract(const Duration(days: 14));
      dir
          .list()
          .where((e) => e is File)
          .forEach((e) async {
            try {
              final stat = await e.stat();
              if (stat.modified.isBefore(cutoff)) await e.delete();
            } catch (_) {}
          })
          .catchError((Object _) {});
    }
    return dir;
  }

  /// 缓存命中时把文件的修改时间刷新到现在：清理是按“两周没用过”来的，
  /// 一直在用的图（长对话里每轮都重发）不该被清掉。一天之内刷过的不重复刷。
  static void _touch(File file) {
    final now = DateTime.now();
    file
        .lastModified()
        .then((modified) async {
          if (now.difference(modified) > const Duration(days: 1)) {
            await file.setLastModified(now);
          }
        })
        .catchError((Object _) {});
  }

  // 路径 + 大小 + 修改时间 → 处理结果（null 表示不用处理或处理不了）
  static final Map<String, File?> _decided = <String, File?>{};

  /// 给一张本地图片，返回真正要发出去的文件：处理过的（JPEG）或原文件。
  /// [converted] 为真时内容已经是 JPEG，调用方要把类型写成 image/jpeg。
  static Future<({File file, bool converted})> wireFile(File original) async {
    try {
      final stat = await original.stat();
      if (stat.type != FileSystemEntityType.file) {
        return (file: original, converted: false);
      }
      final key = sha1
          .convert(
            utf8.encode(
              '${original.absolute.path}|${stat.size}|'
              '${stat.modified.millisecondsSinceEpoch}|v1',
            ),
          )
          .toString();
      if (_decided.containsKey(key)) {
        final hit = _decided[key];
        if (hit == null) return (file: original, converted: false);
        if (await hit.exists()) {
          _touch(hit);
          return (file: hit, converted: true);
        }
      }
      final raf = await original.open();
      final Uint8List head;
      try {
        head = await raf.read(stat.size < 262144 ? stat.size : 262144);
      } finally {
        await raf.close();
      }
      if (!needsWork(inspect(head), stat.size)) {
        _decided[key] = null;
        return (file: original, converted: false);
      }
      final out = File('${(await _cache()).path}/$key.jpg');
      if (await out.exists() && await out.length() > 0) {
        _decided[key] = out;
        _touch(out);
        return (file: out, converted: true);
      }
      final bytes = await original.readAsBytes();
      var result = inspect(head).format == AipImageFormat.heic
          ? await _viaPlatformDecoder(bytes)
          : await ImageCompressor.compressBytes(bytes, _normal);
      if ((result ?? bytes).lengthInBytes > hardCap) {
        result = await ImageCompressor.compressBytes(bytes, _strong) ?? result;
      }
      if (result == null) {
        // 压不动（解不开，或者压完反而更大）：原样发
        _decided[key] = null;
        return (file: original, converted: false);
      }
      final temp = File('${out.path}.part');
      await temp.writeAsBytes(result, flush: true);
      await temp.rename(out.path);
      _decided[key] = out;
      return (file: out, converted: true);
    } catch (_) {
      return (file: original, converted: false);
    }
  }

  /// 用系统的解码器解开（HEIC 等 Dart 这边的库解不了的格式），缩到 [maxLongEdge] 以内，
  /// 再编码成 JPEG。解不开（例如测试环境、旧系统）返回 null。
  static Future<Uint8List?> _viaPlatformDecoder(Uint8List bytes) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width, h = descriptor.height;
      final edge = w > h ? w : h;
      final scale = edge > maxLongEdge ? maxLongEdge / edge : 1.0;
      codec = await descriptor.instantiateCodec(
        targetWidth: (w * scale).round().clamp(1, maxLongEdge),
        targetHeight: (h * scale).round().clamp(1, maxLongEdge),
      );
      final frame = await codec.getNextFrame();
      image = frame.image;
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final width = image.width, height = image.height;
      if (data == null) return null;
      return await compute(_encodeJpeg, (
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        width,
        height,
      ));
    } catch (_) {
      return null;
    } finally {
      // 0.2.15：中途出错（解码失败、toByteData 抛错等）也把原生资源释放掉
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  /// 处理后的文件 [processedPath] 读不出来了：忘掉它，下次重新处理。
  static void forget(String processedPath) {
    _decided.removeWhere((_, file) => file?.path == processedPath);
  }

  /// 这张图发出去时（未编码）有多大——给本地预检估算用。
  static Future<int> wireLength(File original) async {
    final wire = await wireFile(original);
    try {
      return await wire.file.length();
    } catch (_) {
      // 处理后的那份读不到了（缓存被清）：按原图算，发的时候也会退回原图
      forget(wire.file.path);
      return original.length();
    }
  }
}

/// 图片 / 请求太大这一类报错的中文说明；不是这类错误时返回空串。
/// [status] 是 HTTP 状态码，[body] 是网关或上游返回的原文。
String aipImageErrorHint(int status, String body) {
  final text = body.toLowerCase();
  bool has(Pattern p) => text.contains(p);
  if (has(
        RegExp(
          r'image exceeds|image[^.]{0,40}too large|image size[^.]{0,40}exceed',
        ),
      ) ||
      has(RegExp(r'below \d+ ?mb in size'))) {
    return '\n\n有图片太大，模型那边没有接受。请换小一点的图，或者少发几张再试。';
  }
  if (has(
    RegExp(
      r'image dimensions exceed|dimensions[^.]{0,40}exceed|max allowed size',
    ),
  )) {
    return '\n\n有图片的尺寸（宽或高）超过了模型的上限。请把图片缩小后再发；对话里旧图片很多时，新开一个对话再试。';
  }
  if (has(
    RegExp(r'at most \d+ images|too many images|maximum number of images'),
  )) {
    return '\n\n这次请求带的图片太多了（包括这个对话里之前发过的）。请新开一个对话，或少发几张。';
  }
  if (has(
    RegExp(
      r'could not process image|invalid image|unsupported image|image format',
    ),
  )) {
    return '\n\n有一张图片模型读不了（格式不支持或文件损坏）。请换成 JPG 或 PNG 再发。';
  }
  if (status == 413 ||
      has(
        RegExp(
          r'request_too_large|request entity too large|payload too large|request exceeds the maximum',
        ),
      )) {
    return '\n\n这次请求太大，服务器没有接收，多半是图片太多或太大（对话里之前发过的图片也算）。'
        '请删掉几张图片，或新开一个对话再试。';
  }
  return '';
}

Uint8List _encodeJpeg((Uint8List, int, int) rgba) => img.encodeJpg(
  img.Image.fromBytes(
    width: rgba.$2,
    height: rgba.$3,
    bytes: rgba.$1.buffer,
    bytesOffset: rgba.$1.offsetInBytes,
    numChannels: 4,
  ),
  quality: 85,
);
