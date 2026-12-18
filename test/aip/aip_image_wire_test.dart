// 发图前的处理和图片类报错的说明（0.1.9）：lib/aip/aip_image_wire.dart。
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_image_wire.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/core/models/request_budget.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_helpers.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/network/provider_http_exception.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

/// 一张压不动的图（每个像素都是随机色），模拟内容很满的截图 / 照片。
img.Image _noise(int width, int height, int seed) {
  final random = math.Random(seed);
  final image = img.Image(width: width, height: height);
  for (final pixel in image) {
    pixel
      ..r = random.nextInt(256)
      ..g = random.nextInt(256)
      ..b = random.nextInt(256);
  }
  return image;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('aip-wire-test');
    AipImageWire.debugCacheDir = Directory('${dir.path}/cache');
  });

  tearDown(() {
    AipImageWire.debugCacheDir = null;
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  File write(String name, List<int> bytes) =>
      File('${dir.path}/$name')..writeAsBytesSync(bytes);

  group('认格式和宽高（只看文件头）', () {
    test('PNG、JPEG 读得出宽高；WebP、HEIC 认得出格式', () {
      final png = img.encodePng(img.Image(width: 321, height: 123));
      var info = AipImageWire.inspect(Uint8List.fromList(png));
      expect(info.format, AipImageFormat.png);
      expect((info.width, info.height), (321, 123));
      expect(info.longEdge, 321);

      final jpg = img.encodeJpg(img.Image(width: 640, height: 2400));
      info = AipImageWire.inspect(Uint8List.fromList(jpg));
      expect(info.format, AipImageFormat.jpeg);
      expect((info.width, info.height), (640, 2400));

      Uint8List header(String a, String b) => Uint8List.fromList([
        ...ascii.encode(a),
        0,
        0,
        0,
        0,
        ...ascii.encode(b),
        0,
        0,
        0,
        0,
      ]);
      expect(
        AipImageWire.inspect(header('RIFF', 'WEBP')).format,
        AipImageFormat.webp,
      );
      expect(
        AipImageWire.inspect(
          Uint8List.fromList([0, 0, 0, 24, ...ascii.encode('ftypheic'), 0, 0]),
        ).format,
        AipImageFormat.heic,
      );
      expect(
        AipImageWire.inspect(
          Uint8List.fromList(utf8.encode('%PDF-1.7 ...')),
        ).format,
        AipImageFormat.other,
      );
    });

    test('哪些图要处理', () {
      const kb = 1024;
      bool needs(AipImageFormat f, int? w, int? h, int bytes) =>
          AipImageWire.needsWork(AipImageInfo(f, w, h), bytes);
      // 小图原样发，小的 PNG 截图保持无损
      expect(needs(AipImageFormat.png, 1080, 1920, 400 * kb), isFalse);
      expect(needs(AipImageFormat.jpeg, 1568, 1176, 500 * kb), isFalse);
      // 长边超过 2000：哪怕文件很小也要缩
      expect(needs(AipImageFormat.jpeg, 4000, 3000, 300 * kb), isTrue);
      expect(needs(AipImageFormat.png, 1080, 2340, 300 * kb), isTrue);
      // 大的 PNG / WebP 转 JPEG；大的 JPEG 重压
      expect(needs(AipImageFormat.png, 1080, 1920, 900 * kb), isTrue);
      expect(needs(AipImageFormat.webp, null, null, 900 * kb), isTrue);
      expect(needs(AipImageFormat.jpeg, 1600, 1200, 1800 * kb), isTrue);
      // 超过硬上限的一律处理（包括动图）
      expect(needs(AipImageFormat.gif, 800, 600, 4000 * kb), isTrue);
      expect(needs(AipImageFormat.gif, 800, 600, 900 * kb), isFalse);
      // HEIC 模型接口不认：不管大小都要转
      expect(needs(AipImageFormat.heic, null, null, 200 * kb), isTrue);
      // 不是图片的不碰
      expect(needs(AipImageFormat.other, null, null, 9000 * kb), isFalse);
    });
  });

  group('处理', () {
    test('又大又长的 PNG：转成 JPEG、长边不超过 2000、明显变小；结果有缓存', () async {
      final source = write('shot.png', img.encodePng(_noise(2600, 1200, 1)));
      final before = source.lengthSync();
      expect(before, greaterThan(AipImageWire.hardCap));

      final wire = await AipImageWire.wireFile(source);
      expect(wire.converted, isTrue);
      final bytes = wire.file.readAsBytesSync();
      final info = AipImageWire.inspect(bytes);
      expect(info.format, AipImageFormat.jpeg);
      expect(info.longEdge, lessThanOrEqualTo(AipImageWire.maxLongEdge));
      expect(bytes.length, lessThan(before ~/ 2));
      expect(bytes.length, lessThanOrEqualTo(AipImageWire.hardCap));
      // 原图不动
      expect(source.lengthSync(), before);

      // 第二次直接用缓存里的同一个文件，不重新压
      final modified = wire.file.lastModifiedSync();
      final again = await AipImageWire.wireFile(source);
      expect(again.file.path, wire.file.path);
      expect(again.file.lastModifiedSync(), modified);
      expect(await AipImageWire.wireLength(source), bytes.length);
    });

    test('缓存命中时刷新修改时间（一直在用的图不会被“两周没用过”清掉）', () async {
      final source = write('used.png', img.encodePng(_noise(1400, 900, 5)));
      final wire = await AipImageWire.wireFile(source);
      expect(wire.converted, isTrue);
      final old = DateTime.now().subtract(const Duration(days: 10));
      wire.file.setLastModifiedSync(old);
      await AipImageWire.wireFile(source);
      // 刷新是顺手做的，不等它；给它一点时间
      for (var i = 0; i < 40; i++) {
        if (wire.file.lastModifiedSync().isAfter(old)) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        DateTime.now().difference(wire.file.lastModifiedSync()),
        lessThan(const Duration(minutes: 1)),
      );
    });

    test('处理后的那份读不到了（缓存被清、被占）：发的是原图，不会把图丢掉', () async {
      final source = write('lost.png', img.encodePng(_noise(1400, 900, 6)));
      final first = await aipEncodeWireImage(source.path);
      expect(first!.mime, 'image/jpeg');

      // 把缓存里那个文件换成一个同名的目录：既读不了，也没法重新生成
      final cached = (await AipImageWire.wireFile(source)).file;
      cached.deleteSync();
      Directory(cached.path).createSync();

      final again = await aipEncodeWireImage(source.path);
      expect(again, isNotNull);
      expect(again!.mime, isNull, reason: '退回原图，类型照原图的来');
      expect(base64Decode(again.base64), source.readAsBytesSync());
      expect(await AipImageWire.wireLength(source), source.lengthSync());
      final url = await tryEncodeBase64DataUrl(source.path);
      expect(url, startsWith('data:image/png;base64,'));
    });

    test('小图、不是图片的文件、不存在的文件：原样', () async {
      final small = write(
        'small.png',
        img.encodePng(img.Image(width: 64, height: 64)),
      );
      expect((await AipImageWire.wireFile(small)).converted, isFalse);
      expect((await AipImageWire.wireFile(small)).file.path, small.path);

      final pdf = write('doc.pdf', List.filled(5 * 1024 * 1024, 0x25));
      expect((await AipImageWire.wireFile(pdf)).converted, isFalse);

      final missing = File('${dir.path}/nope.png');
      expect((await AipImageWire.wireFile(missing)).file.path, missing.path);
    });

    test('HEIC 在这里解不开（要靠手机系统的解码器；这是个伪造的文件）：原样交给后面的预检', () async {
      final heic = write('photo.heic', [
        0, 0, 0, 24, ...ascii.encode('ftypheic'), //
        ...List.filled(4 * 1024 * 1024, 7),
      ]);
      final wire = await AipImageWire.wireFile(heic);
      expect(wire.converted, isFalse);
      expect(wire.file.path, heic.path);
    });
  });

  group('请求体', () {
    late FakeGateway gw;
    late HttpServer server;
    late http.Client fake;
    late List<({String path, int bytes, Map<String, dynamic> body})> seen;
    HttpOverrides? previous;

    setUp(() async {
      gw = FakeGateway();
      fake = gw.client();
      seen = [];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final raw = await req.fold<BytesBuilder>(
          BytesBuilder(copy: false),
          (b, chunk) => b..add(chunk),
        );
        final bytes = raw.takeBytes();
        final body = utf8.decode(bytes);
        final res = req.response;
        final path = req.uri.path;
        if (path == '/v1/messages' || path == '/v1/chat/completions') {
          seen.add((
            path: path,
            bytes: bytes.length,
            body: jsonDecode(body) as Map<String, dynamic>,
          ));
          // 用不着真的回答：给一个 413，顺带核对报错的说明
          res.statusCode = 413;
          res.headers.contentType = ContentType.json;
          res.write(
            '{"error":{"type":"request_too_large","message":"Request exceeds the maximum size"}}',
          );
          await res.close();
          return;
        }
        final headers = <String, String>{};
        req.headers.forEach((k, v) => headers[k.toLowerCase()] = v.join(','));
        final forwarded =
            http.Request(
                req.method,
                Uri.parse('https://${req.headers.host}${req.uri}'),
              )
              ..headers.addAll(headers)
              ..body = body;
        final r = await http.Response.fromStream(await fake.send(forwarded));
        res.statusCode = r.statusCode;
        res.headers.contentType = ContentType.json;
        res.add(r.bodyBytes);
        await res.close();
      });
      previous = HttpOverrides.current;
      HttpOverrides.global = AipHttpOverrides();
      AipNetworkGuard.debugGatewayConnector = (url) =>
          Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
    });

    tearDown(() async {
      AipNetworkGuard.debugGatewayConnector = null;
      HttpOverrides.global = previous;
      await server.close(force: true);
    });

    test('9 张大 PNG（原样发要 30 多 MB）：发出去的是 9 张 JPEG，请求体落在上限以内；413 有中文说明', () async {
      final paths = <String>[
        for (var i = 0; i < 9; i++)
          write('big$i.png', img.encodePng(_noise(1100, 800, i))).path,
      ];
      final rawTotal = paths.fold<int>(
        0,
        (sum, p) => sum + File(p).lengthSync(),
      );
      // 不处理的话，编码后就超过图片合计的上限（20 MiB）了
      expect(
        rawTotal * 4 ~/ 3,
        greaterThan(const RequestBudget().totalImageBytes),
      );

      final session = AipSession(
        store: MemoryAipSecureStore(),
        deviceModel: () async => 'Pixel 9',
      );
      AipSession.instance = session;
      await session.login(gw.email, gw.password);
      final settings = SettingsProvider(
        (await createBusinessTestHarness()).preferences,
      );
      await settings.loaded;
      addTearDown(settings.dispose);
      await AipProviderSync.refresh(settings);

      Future<Object?> send(String provider, String model) async {
        try {
          await ChatApiService.sendMessageStream(
            config: settings.getProviderConfig(provider),
            modelId: model,
            messages: const [
              {'role': 'user', 'content': '这九张图里有什么？'},
            ],
            userImagePaths: paths,
          ).drain<void>();
        } catch (e) {
          return e;
        }
        return null;
      }

      // Claude
      final claudeError = await send('Claude', 'claude-opus-5-5');
      final claude = seen.single;
      final content =
          ((claude.body['messages'] as List).last as Map)['content'] as List;
      final images = [
        for (final part in content)
          if ((part as Map)['type'] == 'image') part['source'] as Map,
      ];
      expect(images, hasLength(9));
      for (final source in images) {
        expect(source['media_type'], 'image/jpeg');
        final bytes = base64Decode(source['data'] as String);
        expect(AipImageWire.inspect(bytes).format, AipImageFormat.jpeg);
        expect(bytes.length, lessThanOrEqualTo(AipImageWire.hardCap));
      }
      expect(claude.bytes, lessThan(const RequestBudget().bodyBytes));
      expect(claude.bytes, lessThan(rawTotal));
      expect(claudeError.toString(), contains('HTTP 413'));
      expect(claudeError.toString(), contains('这次请求太大'));

      // GPT（Chat Completions）
      seen.clear();
      await send('GPT', 'gpt-6.1-sol');
      final gpt = seen.single;
      final gptContent =
          ((gpt.body['messages'] as List).last as Map)['content'] as List;
      final urls = [
        for (final part in gptContent)
          if ((part as Map)['type'] == 'image_url')
            (part['image_url'] as Map)['url'] as String,
      ];
      expect(urls, hasLength(9));
      for (final url in urls) {
        expect(url, startsWith('data:image/jpeg;base64,'));
      }
      expect(gpt.bytes, lessThan(const RequestBudget().bodyBytes));
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('报错说明', () {
    test('413 和上游“图片太大 / 尺寸 / 太多 / 读不了”各有一句人话；别的错误不加', () {
      expect(aipImageErrorHint(413, ''), contains('这次请求太大'));
      expect(
        aipImageErrorHint(
          400,
          '{"error":{"message":"image exceeds 5 MB maximum: 6291456 bytes > 5242880 bytes"}}',
        ),
        contains('有图片太大'),
      );
      expect(
        aipImageErrorHint(
          400,
          'messages.0.content.3.image.source.base64.data: At most 100 images are allowed',
        ),
        contains('图片太多'),
      );
      expect(
        aipImageErrorHint(
          400,
          'image dimensions exceed max allowed size for many-image requests: 2000 pixels',
        ),
        contains('尺寸'),
      );
      expect(
        aipImageErrorHint(
          400,
          '{"error":{"message":"Could not process image"}}',
        ),
        contains('读不了'),
      );
      expect(aipImageErrorHint(500, 'internal error'), '');
      expect(aipImageErrorHint(400, 'invalid model'), '');
    });

    test('网关回 413 时，错误里带上这句说明', () {
      final e = ProviderHttpException(
        http.Response('<html>413 Request Entity Too Large</html>', 413),
        '<html>413 Request Entity Too Large</html>',
      );
      expect(e.message, contains('HTTP 413'));
      expect(e.message, contains('这次请求太大'));
    });
  });
}
