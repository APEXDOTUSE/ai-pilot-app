// 应用更新在真机上的接线：安装、“安装未知应用”的开关和可用空间走原生通道 aip/update，
// 前后台切换用 WidgetsBindingObserver。逻辑见 aip_update.dart。
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'aip_telemetry.dart';
import 'aip_update.dart';
import 'pages/aip_update_ui.dart';

class _AndroidUpdatePlatform implements AipUpdatePlatform {
  _AndroidUpdatePlatform() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'result' && call.arguments is Map) {
        final a = call.arguments as Map;
        final status = a['status'];
        final message = a['message'];
        if (status is int) {
          onInstallResult?.call(status, message is String ? message : null);
        }
      }
      return null;
    });
  }

  static const MethodChannel _channel = MethodChannel('aip/update');

  @override
  void Function(int status, String? message)? onInstallResult;

  /// 应用私有缓存目录下的 update/。原生一侧只接受这个目录里的 .apk。
  @override
  Future<Directory> updateDir() async =>
      Directory('${(await getTemporaryDirectory()).path}/update');

  @override
  Future<int?> freeBytes(String path) async {
    try {
      return await _channel.invokeMethod<int>('freeBytes', {'path': path});
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> canInstall() async =>
      await _channel.invokeMethod<bool>('canInstall') ?? true;

  @override
  Future<void> openInstallSettings() =>
      _channel.invokeMethod<void>('openSettings');

  @override
  Future<void> install(String apkPath) =>
      _channel.invokeMethod<void>('install', {'path': apkPath});
}

class _Lifecycle with WidgetsBindingObserver {
  _Lifecycle(this._updater);
  final AipUpdater _updater;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_updater.onResumed());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _updater.onPaused();
    }
  }
}

abstract final class AipUpdateBinding {
  /// 上报模块起来之后调用一次。只在安卓上启用；出任何错都不影响启动。
  static Future<void> start(AipTelemetry telemetry, Directory stateDir) async {
    if (!Platform.isAndroid || AipUpdater.instance != null) return;
    try {
      final updater = AipUpdater(
        telemetry: telemetry,
        platform: _AndroidUpdatePlatform(),
        store: FileAipTelemetryStore(
          File('${stateDir.path}/aip_update_v1.json'),
        ),
      );
      await updater.init();
      aipUpdateBrand = telemetry.deviceBrand;
      AipUpdater.holder.value = updater;
      WidgetsBinding.instance.addObserver(_Lifecycle(updater));
    } catch (_) {
      // 更新模块起不来就没有应用内更新，不影响使用
    }
  }
}
