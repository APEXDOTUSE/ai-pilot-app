// 手机端上报在真机上的接线：安装信息从原生取，网络类型用 connectivity_plus，
// 前后台切换用 WidgetsBindingObserver。协议和上报内容见 aip_telemetry.dart。
import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'aip_error_sink.dart';
import 'aip_provider_sync.dart';
import 'aip_selftest.dart';
import 'aip_session.dart';
import 'aip_telemetry.dart';
import 'aip_update_binding.dart';

class _DeviceEnv extends AipTelemetryEnv {
  _DeviceEnv(this._session);

  static const MethodChannel _channel = MethodChannel('aip/device');
  final AipSession _session;
  Map<String, dynamic>? _info;

  Future<Map<String, dynamic>> _native() async =>
      _info ??= Map<String, dynamic>.from(
        await _channel.invokeMethod<Map<Object?, Object?>>('info') ?? const {},
      );

  @override
  Future<Map<String, dynamic>> appInfo() async {
    final i = await _native();
    final first = i['first_install_ms'];
    return {
      'version': i['version'] ?? '',
      'version_code': i['version_code'] ?? 0,
      'package': i['package'] ?? '',
      'abi': i['abi'] ?? 'universal',
      'installer': i['installer'],
      'first_install_at': first is int && first > 0
          ? AipTelemetry.iso(DateTime.fromMillisecondsSinceEpoch(first))
          : null,
    };
  }

  @override
  Future<Map<String, dynamic>> deviceInfo() async {
    final i = await _native();
    return {
      'os': 'android',
      'os_version': i['os_version'] ?? '',
      'sdk': i['sdk'] ?? 0,
      'brand': i['brand'] ?? '',
      'manufacturer': i['manufacturer'] ?? '',
      'model': i['model'] ?? '',
      'abis': i['abis'] ?? const <String>[],
      'locale': i['locale'] ?? '',
      'tz': i['tz'] ?? '',
    };
  }

  @override
  Future<String> netType() async {
    final r = await Connectivity().checkConnectivity();
    if (r.contains(ConnectivityResult.vpn)) return 'vpn';
    if (r.contains(ConnectivityResult.wifi)) return 'wifi';
    if (r.contains(ConnectivityResult.mobile)) return 'cellular';
    if (r.contains(ConnectivityResult.ethernet)) return 'ethernet';
    if (r.isEmpty || r.every((e) => e == ConnectivityResult.none)) {
      return 'none';
    }
    return 'other';
  }

  @override
  AipModelRef? currentModel() {
    final s = AipProviderSync.settings;
    final provider = s?.currentModelProvider;
    final id = s?.currentModelId;
    if (provider == null || id == null) return null;
    return (provider: provider, id: id);
  }

  @override
  AipSession get session => _session;

  /// 自检包登录的是假网关上的假账号：按未登录上报。
  @override
  bool get reportAsLoggedOut => kAipSelfTest;
}

class _Lifecycle with WidgetsBindingObserver {
  _Lifecycle(this._telemetry);
  final AipTelemetry _telemetry;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_telemetry.onResumed());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_telemetry.onPaused());
    }
  }
}

abstract final class AipTelemetryBinding {
  /// 启动时调用一次（登录前后都行）。只在安卓上启用；出任何错都不影响启动。
  static Future<void> start(AipSession session) async {
    if (!Platform.isAndroid || AipTelemetry.instance != null) return;
    try {
      // 放在应用文档目录的根上：不随登录的账号切换
      final dir = await getApplicationDocumentsDirectory();
      final telemetry = AipTelemetry(
        env: _DeviceEnv(session),
        store: FileAipTelemetryStore(File('${dir.path}/aip_telemetry_v1.json')),
      );
      await telemetry.init();
      AipTelemetry.instance = telemetry;
      // 应用更新（下载、安装、结果上报）：候选版本来自上报的答复
      await AipUpdateBinding.start(telemetry, dir);
      AipErrorSink.handler = telemetry.recordError;
      WidgetsBinding.instance.addObserver(_Lifecycle(telemetry));
      Timer(const Duration(seconds: 3), () async {
        await telemetry.reportStart();
        if (kAipSelfTest) {
          AipSelfTest.log(
            'telemetry start ok=${telemetry.lastOkAt != null} '
            'install=${telemetry.installId.substring(0, 8)} '
            'dropped=${telemetry.lastDropped}',
          );
        }
      });
    } catch (_) {
      // 上报起不来就不报
    }
  }
}
