// 0.2.4 问题 2：拍照。
// 根因（0.2.3 之前）：Android 上先用 permission_handler 申请 CAMERA，可清单里没有声明 CAMERA，
// 系统直接回“拒绝”，于是一点相机就提示“相机权限被拒绝”，根本没打开相机。
// 12-14 起 Android 不再申请（交给系统相机应用拍，image_picker 在清单没声明 CAMERA 时也不申请）；
// 0.2.4 补：拍照失败按原因说人话；拍照期间进程被系统收掉时，回来把照片放回拍照时所在的对话
// （审查后：拍照前记下对话 id，找回时回到那个对话；对话不在了就问用户，不悄悄放）。
import 'package:Kelivo/utils/image_compressor.dart';
import 'package:Kelivo/features/home/services/file_upload_service.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

class _Camera extends ImagePickerPlatform {
  _Camera({this.result, this.lost, this.log});
  final XFile? result;
  final LostDataResponse? lost;
  final List<String>? log;
  final List<ImageSource> requested = <ImageSource>[];

  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) async {
    requested.add(source);
    log?.add('camera');
    return result;
  }

  @override
  Future<LostDataResponse> getLostData() async =>
      lost ?? LostDataResponse.empty();
}

void main() {
  late ImagePickerPlatform original;
  setUp(() => original = ImagePickerPlatform.instance);
  tearDown(() => ImagePickerPlatform.instance = original);

  Future<(FileUploadService, BuildContext, List<String>)> setup(
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    final enqueued = <String>[];
    final service = FileUploadService(
      getContext: () => context,
      mediaController: ChatInputBarController(),
      isImageCropperEnabled: () => false,
      getImageCompressConfig: () {
        enqueued.add('photo');
        return const ImageCompressConfig(enabled: false, quality: 85, maxLongEdge: 2048, includeTransparent: false);
      },
    );
    return (service, context, enqueued);
  }

  testWidgets('点相机：直接交给系统相机（不先申请权限），拍好的照片进输入框', (tester) async {
    final camera = _Camera(result: XFile('/tmp/shot.jpg'));
    ImagePickerPlatform.instance = camera;
    final (service, context, enqueued) = await setup(tester);
    await service.onPickCamera(context);
    expect(camera.requested, [ImageSource.camera]);
    expect(enqueued, ['photo']);
  });

  testWidgets('取消拍照：什么都不加，也不提示', (tester) async {
    ImagePickerPlatform.instance = _Camera();
    final (service, context, enqueued) = await setup(tester);
    await service.onPickCamera(context);
    await tester.pump();
    expect(enqueued, isEmpty);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('拍照前记下所在的对话，回来（拍了、取消、出错都算）就清掉', (tester) async {
    for (final result in [XFile('/tmp/shot.jpg'), null]) {
      final log = <String>[];
      ImagePickerPlatform.instance = _Camera(result: result, log: log);
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final context = tester.element(find.byType(Scaffold));
      final service = FileUploadService(
        getContext: () => context,
        mediaController: ChatInputBarController(),
        isImageCropperEnabled: () => false,
        getImageCompressConfig: () => const ImageCompressConfig(enabled: false, quality: 85, maxLongEdge: 2048, includeTransparent: false),
        onCameraLaunch: () async => log.add('mark'),
        onCameraReturn: () async => log.add('clear'),
      );
      await service.onPickCamera(context);
      expect(log, ['mark', 'camera', 'clear']);
    }
  });

  test('找回的照片回哪个对话：记下的对话还在就回它；不在了、没记下、太久了都交给用户决定', () {
    final now = DateTime(2026, 12, 17, 12);
    final pending = (conversationId: 'A', at: now.subtract(const Duration(minutes: 3)));
    expect(
      FileUploadService.lostCaptureConversation(pending: pending, exists: (id) => id == 'A', now: now),
      'A',
    );
    expect(
      FileUploadService.lostCaptureConversation(pending: pending, exists: (_) => false, now: now),
      isNull,
      reason: '对话已经删了',
    );
    expect(
      FileUploadService.lostCaptureConversation(pending: null, exists: (_) => true, now: now),
      isNull,
      reason: '没记下',
    );
    expect(
      FileUploadService.lostCaptureConversation(
        pending: (conversationId: 'A', at: now.subtract(const Duration(days: 2))),
        exists: (_) => true,
        now: now,
      ),
      isNull,
      reason: '记下太久了',
    );
  });

  test('找回丢失的拍照数据：有照片 / 拍照出错 / 什么都没有', () async {
    FileUploadService.debugAssumeAndroid = true;
    addTearDown(() => FileUploadService.debugAssumeAndroid = false);
    final service = FileUploadService(
      getContext: () => throw StateError('不该用到'),
      mediaController: ChatInputBarController(),
      isImageCropperEnabled: () => false,
      getImageCompressConfig: () => const ImageCompressConfig(enabled: false, quality: 85, maxLongEdge: 2048, includeTransparent: false),
    );
    ImagePickerPlatform.instance = _Camera(
      lost: LostDataResponse(files: [XFile('/tmp/lost.jpg')], type: RetrieveType.image),
    );
    final got = await service.retrieveLostCapture();
    expect(got!.files.map((f) => f.path), ['/tmp/lost.jpg']);
    expect(got.failed, isFalse);

    ImagePickerPlatform.instance = _Camera(
      lost: LostDataResponse(exception: PlatformException(code: 'x'), type: RetrieveType.image),
    );
    final failed = await service.retrieveLostCapture();
    expect(failed!.files, isEmpty);
    expect(failed.failed, isTrue);

    ImagePickerPlatform.instance = _Camera();
    expect(await service.retrieveLostCapture(), isNull);
  });

  test('拍照失败按原因说人话，不再一律“图片加载失败”', () {
    expect(
      FileUploadService.cameraFailureMessage(
        PlatformException(code: 'no_available_camera'),
      ),
      contains('没有可用的相机应用'),
    );
    expect(
      FileUploadService.cameraFailureMessage(
        PlatformException(code: 'camera_access_denied'),
      ),
      contains('相机权限'),
    );
    expect(
      FileUploadService.cameraFailureMessage(StateError('x')),
      '拍照没有成功，请再试一次',
    );
  });
}
