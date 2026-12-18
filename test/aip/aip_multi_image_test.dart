// 一次选多张图片（0.1.8）：
//   1. 相册走 Android 照片选择器，多选，上限 = 这条消息还剩的位置（一条最多 9 张），超出有提示；
//   2. 拍照仍然一次一张；
//   3. 多张图按 Claude（/v1/messages）、GPT（/v1/chat/completions 和 /v1/responses）
//      各自的格式发出去，顺序不变。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Kelivo/aip/aip_image_limit.dart';
import 'package:Kelivo/aip/aip_network_guard.dart';
import 'package:Kelivo/aip/aip_provider_sync.dart';
import 'package:Kelivo/aip/aip_secure_store.dart';
import 'package:Kelivo/aip/aip_session.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/features/home/services/file_upload_service.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:Kelivo/utils/image_compressor.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

import '../support/business_test_harness.dart';
import 'fake_gateway.dart';

/// 假的相册 / 相机：记下面板被要求的张数上限，按设定返回若干张。
class _FakePicker extends ImagePickerPlatform {
  List<String> gallery = <String>[];
  String? camera;
  final List<int?> multiLimits = <int?>[];
  int singleGalleryCalls = 0;
  int cameraCalls = 0;

  @override
  Future<List<XFile>> getMultiImageWithOptions({
    MultiImagePickerOptions options = const MultiImagePickerOptions(),
  }) async {
    multiLimits.add(options.limit);
    return gallery.map(XFile.new).toList();
  }

  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) async {
    if (source == ImageSource.camera) {
      cameraCalls++;
      return camera == null ? null : XFile(camera!);
    }
    singleGalleryCalls++;
    return gallery.isEmpty ? null : XFile(gallery.first);
  }
}

/// 现做一张 1×1 的 PNG（[r] [g] [b] 不同则文件内容不同，方便核对顺序）。
Uint8List _png(int r, int g, int b) {
  int crc(List<int> bytes) {
    var c = 0xffffffff;
    for (final byte in bytes) {
      c ^= byte;
      for (var k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? (c >> 1) ^ 0xedb88320 : c >> 1;
      }
    }
    return c ^ 0xffffffff;
  }

  List<int> u32(int v) => [
    (v >> 24) & 0xff,
    (v >> 16) & 0xff,
    (v >> 8) & 0xff,
    v & 0xff,
  ];
  List<int> chunk(String type, List<int> data) {
    final body = [...ascii.encode(type), ...data];
    return [...u32(data.length), ...body, ...u32(crc(body))];
  }

  return Uint8List.fromList([
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
    // 宽 1、高 1、8 位、RGB
    ...chunk('IHDR', [...u32(1), ...u32(1), 8, 2, 0, 0, 0]),
    ...chunk('IDAT', zlib.encode([0, r, g, b])),
    ...chunk('IEND', const []),
  ]);
}

final List<String> _pngs = [
  base64Encode(_png(255, 0, 0)),
  base64Encode(_png(0, 255, 0)),
  base64Encode(_png(0, 0, 255)),
];

String _sse(List<(String?, Map<String, dynamic>)> events, {bool done = false}) {
  final b = StringBuffer();
  for (final (name, data) in events) {
    if (name != null) b.writeln('event: $name');
    b.writeln('data: ${jsonEncode(data)}');
    b.writeln();
  }
  if (done) b.writeln('data: [DONE]\n');
  return b.toString();
}

final _claudeStream = _sse([
  (
    'message_start',
    {
      'type': 'message_start',
      'message': {
        'id': 'msg_1',
        'type': 'message',
        'role': 'assistant',
        'model': 'claude-opus-5-5',
        'content': <dynamic>[],
        'usage': {'input_tokens': 12, 'output_tokens': 1},
      },
    },
  ),
  (
    'content_block_start',
    {
      'type': 'content_block_start',
      'index': 0,
      'content_block': {'type': 'text', 'text': ''},
    },
  ),
  (
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': '三张图都看到了。'},
    },
  ),
  ('content_block_stop', {'type': 'content_block_stop', 'index': 0}),
  (
    'message_delta',
    {
      'type': 'message_delta',
      'delta': {'stop_reason': 'end_turn', 'stop_sequence': null},
      'usage': {'output_tokens': 8},
    },
  ),
  ('message_stop', {'type': 'message_stop'}),
]);

final _gptStream = _sse([
  (
    null,
    {
      'id': 'chatcmpl-1',
      'object': 'chat.completion.chunk',
      'model': 'gpt-6.1-sol',
      'choices': [
        {
          'index': 0,
          'delta': {'role': 'assistant', 'content': '三张图都看到了。'},
          'finish_reason': null,
        },
      ],
    },
  ),
  (
    null,
    {
      'id': 'chatcmpl-1',
      'object': 'chat.completion.chunk',
      'model': 'gpt-6.1-sol',
      'choices': [
        {'index': 0, 'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
      ],
    },
  ),
], done: true);

final _responsesStream = _sse([
  (
    'response.output_text.delta',
    {'type': 'response.output_text.delta', 'delta': '三张图都看到了。'},
  ),
  (
    'response.completed',
    {
      'type': 'response.completed',
      'response': {
        'id': 'resp_1',
        'status': 'completed',
        'output': <dynamic>[],
        'usage': {'input_tokens': 10, 'output_tokens': 5, 'total_tokens': 15},
      },
    },
  ),
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('张数上限的规则', () {
    test('一条消息最多 9 张', () {
      expect(AipImageLimit.maxPerMessage, 9);
      expect(AipImageLimit.slotsLeft(0), 9);
      expect(AipImageLimit.slotsLeft(7), 2);
      expect(AipImageLimit.slotsLeft(9), 0);
      expect(AipImageLimit.slotsLeft(12), 0);
      expect(AipImageLimit.accepted(0, 5), 5);
      expect(AipImageLimit.accepted(0, 12), 9);
      expect(AipImageLimit.accepted(7, 5), 2);
      expect(AipImageLimit.accepted(9, 1), 0);
      expect(AipImageLimit.fullMessage, contains('9'));
      expect(AipImageLimit.trimmedMessage(2), contains('前 2 张'));
    });
  });

  group('相册多选和拍照', () {
    late _FakePicker picker;
    late ChatInputBarController media;
    late List<String> notices;
    late FileUploadService service;
    late Directory dir;
    ImagePickerPlatform? previous;

    List<String> files(int n, {int from = 0}) => [
      for (var i = from; i < from + n; i++) '${dir.path}/p$i.png',
    ];

    setUp(() {
      dir = Directory.systemTemp.createTempSync('aip-multi-image');
      for (var i = 0; i < 24; i++) {
        File(
          '${dir.path}/p$i.png',
        ).writeAsBytesSync(base64Decode(_pngs[i % _pngs.length]));
      }
      previous = ImagePickerPlatform.instance;
      picker = _FakePicker();
      ImagePickerPlatform.instance = picker;
      media = ChatInputBarController();
      notices = <String>[];
      service = FileUploadService(
        getContext: () => throw StateError('这些用例不需要界面'),
        mediaController: media,
        isImageCropperEnabled: () => false,
        getImageCompressConfig: () => const ImageCompressConfig(
          enabled: true,
          quality: 80,
          maxLongEdge: 2048,
          includeTransparent: false,
        ),
        onNotice: notices.add,
      );
    });

    tearDown(() {
      ImagePickerPlatform.instance = previous!;
    });

    List<String> draftImages() => [
      for (final image in media.snapshotDraft('').images)
        image.sourcePath ?? image.path,
    ];

    test('相册一次选 4 张：4 张都进输入栏，顺序不变，没有提示', () async {
      picker.gallery = files(4);
      await service.onPickPhotos();
      expect(picker.multiLimits, [9]);
      expect(draftImages(), files(4));
      expect(media.draftImageCount, 4);
      expect(notices, isEmpty);
    });

    test('已有 7 张时再开相册：面板的上限是剩下的 2 张', () async {
      media.addImages(files(7));
      picker.gallery = files(2, from: 10);
      await service.onPickPhotos();
      expect(picker.multiLimits, [2]);
      expect(media.draftImageCount, 9);
      expect(notices, isEmpty);
    });

    test('系统面板没管住上限（退回“文件”界面时）：只收前几张并提示', () async {
      picker.gallery = files(12);
      await service.onPickPhotos();
      expect(media.draftImageCount, 9);
      expect(draftImages(), files(9));
      expect(notices, [AipImageLimit.trimmedMessage(9)]);

      // 分两次选：3 张 + 8 张 → 第二次只收 6 张
      final other = ChatInputBarController();
      final second = FileUploadService(
        getContext: () => throw StateError('这些用例不需要界面'),
        mediaController: other,
        isImageCropperEnabled: () => false,
        getImageCompressConfig: () => const ImageCompressConfig(
          enabled: false,
          quality: 80,
          maxLongEdge: 2048,
          includeTransparent: false,
        ),
        onNotice: notices.add,
      );
      notices.clear();
      picker.gallery = files(3);
      await second.onPickPhotos();
      picker.gallery = files(8, from: 3);
      await second.onPickPhotos();
      expect(other.draftImageCount, 9);
      expect(notices, [AipImageLimit.trimmedMessage(6)]);
    });

    test('只剩一个位置：按单张选（插件规定多选上限不能小于 2）', () async {
      media.addImages(files(8));
      picker.gallery = files(1, from: 20);
      await service.onPickPhotos();
      expect(picker.multiLimits, isEmpty);
      expect(picker.singleGalleryCalls, 1);
      expect(media.draftImageCount, 9);
    });

    test('已经 9 张：不打开相册也不打开相机，提示先删几张', () async {
      media.addImages(files(9));
      picker.gallery = files(2, from: 10);
      picker.camera = '${dir.path}/p20.png';
      await service.onPickPhotos();
      await service.onPickCamera(_NoContext());
      expect(picker.multiLimits, isEmpty);
      expect(picker.singleGalleryCalls, 0);
      expect(picker.cameraCalls, 0);
      expect(media.draftImageCount, 9);
      expect(notices, [AipImageLimit.fullMessage, AipImageLimit.fullMessage]);
    });

    test('拍照一次一张，可以接着相册的图继续加', () async {
      picker.gallery = files(2);
      await service.onPickPhotos();
      picker.camera = '${dir.path}/p20.png';
      await service.onPickCamera(_MountedContext());
      expect(picker.cameraCalls, 1);
      expect(media.draftImageCount, 3);
      expect(draftImages().last, '${dir.path}/p20.png');
    });

    test('在相册里什么都没选就返回：输入栏不变', () async {
      picker.gallery = [];
      await service.onPickPhotos();
      expect(media.draftImageCount, 0);
      expect(notices, isEmpty);
    });

    test('删掉一张后位置空出来，可以再加', () async {
      media.addImages(files(9));
      final draft = media.snapshotDraft('');
      media.restoreDraft(
        draft.copyWith(images: draft.images.sublist(0, 8)),
        resetHistory: false,
      );
      expect(media.draftImageCount, 8);
      picker.gallery = files(1, from: 15);
      await service.onPickPhotos();
      expect(media.draftImageCount, 9);
    });

    test('相册用的是 Android 自带的照片选择器', () {
      final android = ImagePickerAndroid();
      expect(android.useAndroidPhotoPicker, isFalse, reason: '插件默认值');
      ImagePickerPlatform.instance = android;
      FileUploadService.useSystemPhotoPicker();
      expect(android.useAndroidPhotoPicker, isTrue);
    });
  });

  group('多张图的请求格式', () {
    late FakeGateway gw;
    late HttpServer server;
    late http.Client fake;
    late List<({String path, Map<String, dynamic> body})> seen;
    late Directory dir;
    late List<String> paths;
    HttpOverrides? previous;

    setUp(() async {
      gw = FakeGateway();
      fake = gw.client();
      seen = [];
      dir = Directory.systemTemp.createTempSync('aip-multi-image-req');
      paths = [
        for (var i = 0; i < 3; i++)
          (File(
            '${dir.path}/shot$i.png',
          )..writeAsBytesSync(base64Decode(_pngs[i]))).path,
      ];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decodeStream(req);
        final res = req.response;
        final path = req.uri.path;
        if (path == '/v1/messages' ||
            path == '/v1/chat/completions' ||
            path == '/v1/responses') {
          seen.add((
            path: path,
            body: jsonDecode(body) as Map<String, dynamic>,
          ));
          res.headers.contentType = ContentType('text', 'event-stream');
          res.add(
            utf8.encode(switch (path) {
              '/v1/messages' => _claudeStream,
              '/v1/responses' => _responsesStream,
              _ => _gptStream,
            }),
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

    Future<SettingsProvider> login() async {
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
      return settings;
    }

    Future<String> send(
      SettingsProvider settings,
      String provider,
      String model,
    ) async {
      final text = StringBuffer();
      await for (final chunk in ChatApiService.sendMessageStream(
        config: settings.getProviderConfig(provider),
        modelId: model,
        messages: const [
          {'role': 'user', 'content': '这三张图分别是什么？'},
        ],
        userImagePaths: paths,
      )) {
        if (chunk is TextDelta) text.write(chunk.text);
      }
      return text.toString();
    }

    test('Claude：三个 image 块（base64）在前，文字在后，顺序不变', () async {
      final settings = await login();
      expect(await send(settings, 'Claude', 'claude-opus-5-5'), '三张图都看到了。');
      final req = seen.single;
      expect(req.path, '/v1/messages');
      final messages = req.body['messages'] as List;
      final content = (messages.last as Map)['content'] as List;
      final images = [
        for (final part in content)
          if ((part as Map)['type'] == 'image') part,
      ];
      expect(images, hasLength(3));
      for (var i = 0; i < 3; i++) {
        final source = images[i]['source'] as Map;
        expect(source['type'], 'base64');
        expect(source['media_type'], 'image/png');
        expect(source['data'], _pngs[i], reason: '第 ${i + 1} 张');
      }
      final texts = [
        for (final part in content)
          if ((part as Map)['type'] == 'text') part['text'],
      ];
      expect(texts.join(), contains('这三张图分别是什么？'));
      // 图片本身不会出现在文字里
      expect(texts.join().contains(_pngs[0]), isFalse);
    });

    test('GPT（Chat Completions）：三个 image_url（data: 地址），顺序不变', () async {
      final settings = await login();
      expect(await send(settings, 'GPT', 'gpt-6.1-sol'), '三张图都看到了。');
      final req = seen.single;
      expect(req.path, '/v1/chat/completions');
      final messages = req.body['messages'] as List;
      final content = (messages.last as Map)['content'] as List;
      final urls = [
        for (final part in content)
          if ((part as Map)['type'] == 'image_url')
            (part['image_url'] as Map)['url'] as String,
      ];
      expect(urls, [for (final png in _pngs) 'data:image/png;base64,$png']);
      expect(
        content.where((p) => (p as Map)['type'] == 'text').single['text'],
        contains('这三张图分别是什么？'),
      );
    });

    test('GPT（Responses）：三个 input_image，顺序不变', () async {
      final settings = await login();
      await settings.setAipGptUseResponses(true);
      expect(await send(settings, 'GPT', 'gpt-6.1-sol'), '三张图都看到了。');
      final req = seen.single;
      expect(req.path, '/v1/responses');
      final input = req.body['input'] as List;
      final user = input.lastWhere((m) => (m as Map)['role'] == 'user') as Map;
      final content = user['content'] as List;
      final urls = [
        for (final part in content)
          if ((part as Map)['type'] == 'input_image')
            part['image_url'] as String,
      ];
      expect(urls, [for (final png in _pngs) 'data:image/png;base64,$png']);
      expect(
        content.where((p) => (p as Map)['type'] == 'input_text').single['text'],
        contains('这三张图分别是什么？'),
      );
    });
  });
}

/// onPickCamera 只用它判断界面还在不在。
class _MountedContext extends Fake implements BuildContext {
  @override
  bool get mounted => true;
}

class _NoContext extends Fake implements BuildContext {
  @override
  bool get mounted => false;
}
