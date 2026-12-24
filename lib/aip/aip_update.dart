// 应用更新：下载、校验、交给系统安装器、上报每一步的结果。
// 协议见 docs/mobile-telemetry.md 第 8～11 节。候选版本由上报模块（aip_telemetry.dart）
// 从平台的答复里取得，这里只负责“拿到候选版本之后”的事。
//
// 几条硬规矩：
// - 安卓不允许应用静默安装：每次都要用户在系统的安装界面上点“更新”。
// - 只从 claude-gpt.cc 下载；跳转到别的域名一律拒绝。
// - 大小和 sha256 都对才交给安装器。
// - 平台拒绝下载（429，或版本被撤下后的 404）时不重试：丢掉已下载的部分，
//   等下一次检查更新之后再来；这期间强制更新也不挡用户。
// - 下载只在应用在前台时进行。
//
// 这个文件不碰界面，也不直接调原生接口（见 [AipUpdatePlatform]），所以可以单测。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'aip_config.dart';
import 'aip_telemetry.dart';

/// 原生一侧的能力。真机实现在 aip_update_binding.dart，测试里用假的。
abstract class AipUpdatePlatform {
  /// 放安装包的目录（应用私有缓存目录下的 update/）。
  Future<Directory> updateDir();

  /// 这个目录所在的存储还剩多少字节；取不到返回 null。
  Future<int?> freeBytes(String path);

  /// 系统是否已允许本应用“安装未知应用”。
  Future<bool> canInstall();

  /// 打开系统里“安装未知应用”的设置页。
  Future<void> openInstallSettings();

  /// 把安装包交给系统安装器。交出去就返回，结果走 [onInstallResult]。
  Future<void> install(String apkPath);

  /// 安装器的结果：status 是 PackageInstaller 的状态码（0 成功，-1 等用户确认，其余失败）。
  void Function(int status, String? message)? onInstallResult;
}

enum AipUpdatePhase {
  /// 没有候选版本。
  none,

  /// 有候选版本，还没开始（或者中途停下了，可以再点）。
  available,
  downloading,
  verifying,

  /// 安装包已备好，但系统还没允许本应用“安装未知应用”。
  needPermission,

  /// 安装包已备好，等用户点“安装”。
  ready,

  /// 已交给系统安装器。
  installing,

  /// 平台暂时不让下载，或者安装包有问题：等下一次检查更新之后再来。
  later,

  /// 这次没成（断网、空间不足等），用户可以重试。
  error,
}

enum _Fetch { done, cancelled, restart, rejected, http, net, badSize }

class _FetchResult {
  const _FetchResult(this.kind, {this.status = 0, this.retryAfterS = 0});
  final _Fetch kind;
  final int status;
  final int retryAfterS;
}

class AipUpdater extends ChangeNotifier {
  AipUpdater({
    required this._telemetry,
    required this._platform,
    required this._store,
    http.Client? client,
    DateTime Function()? now,
    this.origin = AipConfig.gatewayOrigin,
    this.connectTimeout = const Duration(seconds: 20),
    this.stallTimeout = const Duration(seconds: 30),
    this.retryDelays = const [Duration(seconds: 2), Duration(seconds: 5)],
  }) : _client = client ?? http.Client(),
       _now = now ?? DateTime.now;

  /// 真机上由 AipUpdateBinding.start 装好；测试和桌面为空。
  static final ValueNotifier<AipUpdater?> holder = ValueNotifier<AipUpdater?>(
    null,
  );
  static AipUpdater? get instance => holder.value;

  static const int snoozeMs = 3 * 86400000;
  static const int pendingTimeoutMs = 86400000;

  final AipTelemetry _telemetry;
  final AipUpdatePlatform _platform;
  final AipTelemetryStore _store;
  final http.Client _client;
  final DateTime Function() _now;
  final String origin;
  final Duration connectTimeout;
  final Duration stallTimeout;

  /// 下载中断后隔多久重试；重试次数 = 这个列表的长度。
  final List<Duration> retryDelays;

  // ---- 对界面公开的状态 ----
  AipUpdateInfo? candidate;
  AipUpdatePhase phase = AipUpdatePhase.none;

  /// 已下载的字节数（下载中、暂停时有意义）。
  int received = 0;

  /// 给用户看的一句话（失败原因、稍后再试的说明）；没有为空。
  String? notice;

  /// 用户点了下载，但现在用的是移动数据：等界面问过用户再继续。
  bool askCellular = false;

  /// 这次安装需要先去系统设置里允许“安装未知应用”。
  bool neededUnknownSources = false;

  // ---- 持久化的状态 ----
  Map<String, dynamic>? _pending; // {to_code, from_code, at_ms}
  int _snoozeCode = 0;
  int _snoozeUntilMs = 0;
  final List<int> _offered = <int>[];
  int _notBeforeMs = 0;
  Map<String, dynamic>? _deferred; // {code, sha, seen, wanted}

  // ---- 只在内存里 ----
  int _gen = 0;
  bool _busy = false;
  Future<void> _job = Future<void>.value();
  void Function()? _cancelFetch;
  int _seenSeq = 0;
  bool _foreground = true;
  bool _pausedDownload = false;
  bool _cellularOk = false;
  bool _wentToSettings = false;
  bool _promptedThisRun = false;
  int _downloadMs = 0;
  bool _quietStart = false;
  final List<Future<void>> _reports = <Future<void>>[];

  int get _ms => _now().millisecondsSinceEpoch;
  int get currentVersionCode => _telemetry.currentVersionCode;

  /// 安装包大小，给人看的写法（“35 MB”）。
  static String sizeLabel(int bytes) => '${(bytes / 1048576).round()} MB';

  /// 强制更新，而且现在确实下得了：界面要整屏挡住。
  /// 平台暂时不让下载（[AipUpdatePhase.later]）时不挡。
  bool get blocking =>
      candidate?.mandatory == true && phase != AipUpdatePhase.later;

  bool get snoozed =>
      candidate != null &&
      _snoozeCode == candidate!.versionCode &&
      _ms < _snoozeUntilMs;

  /// 要不要主动弹一次提示（普通更新、没被“以后再说”、这次运行还没弹过）。
  bool get shouldPrompt =>
      candidate != null &&
      !candidate!.mandatory &&
      phase == AipUpdatePhase.available &&
      !snoozed &&
      !_promptedThisRun;

  void markPrompted() => _promptedThisRun = true;

  // ---------- 初始化与保存 ----------

  Future<void> init() async {
    Map<String, dynamic>? j;
    try {
      final raw = await _store.read();
      if (raw != null && raw.isNotEmpty) {
        j = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      }
    } catch (_) {
      j = null;
    }
    int n(String k) => j?[k] is int ? j![k] as int : 0;
    if (j?['pending'] is Map) {
      _pending = Map<String, dynamic>.from(j!['pending'] as Map);
    }
    _snoozeCode = n('snooze_code');
    _snoozeUntilMs = n('snooze_until_ms');
    _notBeforeMs = n('not_before_ms');
    if (j?['offered'] is List) {
      _offered.addAll((j!['offered'] as List).whereType<int>());
    }
    if (j?['deferred'] is Map) {
      _deferred = Map<String, dynamic>.from(j!['deferred'] as Map);
    }
    _seenSeq = _telemetry.updateSeq;

    // 上次交给安装器的版本装上了没有
    final p = _pending;
    final cur = currentVersionCode;
    var installedNow = false;
    if (p != null && cur > 0) {
      final to = p['to_code'] is int ? p['to_code'] as int : 0;
      final at = p['at_ms'] is int ? p['at_ms'] as int : 0;
      if (to <= 0) {
        _pending = null;
      } else if (cur >= to) {
        _report('installed', {'from_code': p['from_code'], 'to_code': to});
        _pending = null;
        installedNow = true;
      } else if (_ms - at > pendingTimeoutMs) {
        _report('failed', {
          'to_code': to,
          'code': 'UPDATE_NOT_INSTALLED',
          'at_step': 'install',
        });
        _pending = null;
      }
    }

    candidate = _telemetry.candidate;
    final c = candidate;
    final d = _deferred;
    if (d != null &&
        (c == null || d['code'] != c.versionCode || d['sha'] != c.sha256)) {
      _deferred = null;
      _notBeforeMs = 0;
    }
    await _cleanDir(keep: installedNow ? null : c);
    if (c == null) {
      phase = AipUpdatePhase.none;
    } else if (_deferred != null) {
      phase = AipUpdatePhase.later;
      notice = _laterText;
    } else if (await _readyApk(c) != null) {
      phase = AipUpdatePhase.ready;
    } else {
      phase = AipUpdatePhase.available;
      received = await _partLength(c);
    }
    await _save();
    _platform.onInstallResult = handleInstallResult;
    _telemetry.addListener(_onTelemetry);
  }

  @override
  void dispose() {
    // 0.2.15：页面退出时停掉正在进行的下载 / 检查，并关掉 HTTP 连接
    _gen++;
    _cancelFetch?.call();
    _telemetry.removeListener(_onTelemetry);
    unawaited(_job.catchError((Object _) {}));
    _client.close();
    super.dispose();
  }

  Future<void> _save() async {
    try {
      await _store.write(
        jsonEncode({
          'v': 1,
          'pending': _pending,
          'snooze_code': _snoozeCode,
          'snooze_until_ms': _snoozeUntilMs,
          'offered': _offered,
          'not_before_ms': _notBeforeMs,
          'deferred': _deferred,
        }),
      );
    } catch (_) {
      // 存不下来不影响这次更新
    }
  }

  void _report(String step, Map<String, dynamic> extra) =>
      _track(_telemetry.reportUpdate(step, extra));

  /// 不等结果的后台小事（上报、删文件）：记下来，方便测试等它们做完。
  void _track(Future<void> work) {
    final f = work.catchError((_) {});
    _reports.add(f);
    unawaited(f.whenComplete(() => _reports.remove(f)));
  }

  /// 等正在进行的工作和上报结束（测试用）。
  @visibleForTesting
  Future<void> settle() async {
    await _job;
    while (_reports.isNotEmpty) {
      await Future.wait(List<Future<void>>.of(_reports));
    }
  }

  // ---------- 文件 ----------

  File _apk(Directory dir, AipUpdateInfo c) =>
      File('${dir.path}/${c.versionCode}-${c.abi}.apk');
  File _part(Directory dir, AipUpdateInfo c) =>
      File('${_apk(dir, c).path}.part');
  File _side(Directory dir, AipUpdateInfo c) =>
      File('${_part(dir, c).path}.sha256');

  static Future<void> _rm(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  Future<void> _dropFiles(AipUpdateInfo c, {bool apkToo = true}) async {
    try {
      final dir = await _platform.updateDir();
      await _rm(_part(dir, c));
      await _rm(_side(dir, c));
      if (apkToo) await _rm(_apk(dir, c));
    } catch (_) {}
    received = 0;
  }

  /// 删掉更新目录里不属于 [keep] 的文件（[keep] 为空就全删）。
  Future<void> _cleanDir({AipUpdateInfo? keep}) async {
    try {
      final dir = await _platform.updateDir();
      if (!await dir.exists()) return;
      final prefix = keep == null ? null : '${keep.versionCode}-${keep.abi}.';
      await for (final e in dir.list()) {
        final name = e.uri.pathSegments.lastWhere(
          (s) => s.isNotEmpty,
          orElse: () => '',
        );
        if (prefix != null && name.startsWith(prefix)) continue;
        try {
          await e.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 已经下好、校验过的安装包；没有返回 null。
  Future<File?> _readyApk(AipUpdateInfo c) async {
    try {
      final f = _apk(await _platform.updateDir(), c);
      if (await f.exists() && await f.length() == c.size) return f;
    } catch (_) {}
    return null;
  }

  Future<int> _partLength(AipUpdateInfo c) async {
    try {
      final dir = await _platform.updateDir();
      final part = _part(dir, c);
      final side = _side(dir, c);
      if (await part.exists() &&
          await side.exists() &&
          (await side.readAsString()).trim() == c.sha256) {
        final len = await part.length();
        if (len <= c.size) return len;
      }
    } catch (_) {}
    return 0;
  }

  // ---------- 候选版本的变化 ----------

  void _onTelemetry() => unawaited(_sync());

  Future<void> _sync() async {
    final next = _telemetry.candidate;
    final cur = candidate;
    final same = next == null ? cur == null : next.samePackage(cur);
    if (!same) {
      // 换了版本或者被撤下：停掉下载，原来的文件一并删除
      await _abort();
      candidate = next;
      _deferred = null;
      _notBeforeMs = 0;
      _pausedDownload = false;
      askCellular = false;
      neededUnknownSources = false;
      _wentToSettings = false;
      _promptedThisRun = false;
      _downloadMs = 0;
      notice = null;
      received = 0;
      await _cleanDir(keep: next);
      phase = next == null ? AipUpdatePhase.none : AipUpdatePhase.available;
      await _save();
    } else if (next != null) {
      // 同一个包，说明文字或“是否强制”可能变了
      candidate = next;
    }
    final seq = _telemetry.updateSeq;
    if (seq != _seenSeq) {
      _seenSeq = seq;
      final d = _deferred;
      if (d != null && d['seen'] != true) {
        d['seen'] = true;
        await _save();
      }
    }
    await _maybeLift();
    notifyListeners();
  }

  bool get _deferralActive {
    final d = _deferred;
    return d != null && (d['seen'] != true || _ms < _notBeforeMs);
  }

  /// “等下一次检查更新之后再来”的条件满足了没有：平台又答复过一次，而且过了它要求的时间。
  Future<void> _maybeLift() async {
    final d = _deferred;
    if (d == null || _deferralActive) return;
    final wanted = d['wanted'] == true;
    _deferred = null;
    _notBeforeMs = 0;
    notice = null;
    if (phase == AipUpdatePhase.later) {
      phase = candidate == null
          ? AipUpdatePhase.none
          : AipUpdatePhase.available;
    }
    await _save();
    notifyListeners();
    // 用户之前点过“下载并安装”的：现在自动再试一次
    if (wanted && _foreground && candidate != null) {
      unawaited(start(allowCellular: _cellularOk));
    }
  }

  static const String _laterText = '暂时无法下载更新，稍后会自动再试。';

  Future<void> _defer(
    AipUpdateInfo c, {
    int retryAfterS = 0,
    String? text,
  }) async {
    await _dropFiles(c);
    _deferred = {
      'code': c.versionCode,
      'sha': c.sha256,
      'seen': false,
      'wanted': true,
    };
    // 平台给了等待时间就按它的；没给也至少等一分钟，免得一来一回地连续重试
    _notBeforeMs = _ms + (retryAfterS > 60 ? retryAfterS : 60) * 1000;
    phase = AipUpdatePhase.later;
    notice = text ?? _laterText;
    await _save();
    notifyListeners();
  }

  /// 停掉正在进行的下载，等它把文件关好。
  Future<void> _abort() async {
    _gen++;
    _cancelFetch?.call();
    try {
      await _job;
    } catch (_) {}
  }

  // ---------- 提示 ----------

  /// 界面第一次把这个版本显示给用户时调用。
  void markOffered() {
    final c = candidate;
    if (c == null || _offered.contains(c.versionCode)) return;
    _offered.add(c.versionCode);
    while (_offered.length > 10) {
      _offered.removeAt(0);
    }
    unawaited(_save());
    _report('offered', {'to_code': c.versionCode, 'mandatory': c.mandatory});
  }

  /// “以后再说”：同一个版本 3 天内不再主动提示。
  Future<void> snooze() async {
    final c = candidate;
    if (c == null) return;
    _snoozeCode = c.versionCode;
    _snoozeUntilMs = _ms + snoozeMs;
    await _save();
    notifyListeners();
  }

  /// 正在检查更新（设置页/关于页显示“正在检查…”用）。
  bool _checking = false;
  bool get checking => _checking;
  Future<bool>? _checkJob;

  /// 最近一次检查更新失败的原因（给人看的短句）；成功时为空。
  String? get checkError => _telemetry.lastCheckError;

  /// 用户点“检查更新”。返回这次有没有问到平台（10 秒窗口内返回上一次检查的结果）。
  /// 手动检查不看“以后再说”和“本次已提示”，也不受自动上报的退避影响。
  /// 检查进行中再点，共用同一次请求。
  Future<bool> check() {
    final running = _checkJob;
    if (running != null) return running;
    _checking = true;
    notifyListeners();
    final job = _runCheck().whenComplete(() {
      _checkJob = null;
      _checking = false;
      notifyListeners();
    });
    _checkJob = job;
    return job;
  }

  Future<bool> _runCheck() async {
    bool ok;
    try {
      ok = await _telemetry.check();
    } catch (_) {
      ok = false;
    }
    await _sync();
    return ok;
  }

  // ---------- 下载 → 校验 → 安装 ----------

  /// 用户点了“下载并安装”（或“重试”“安装”）。
  /// [allowCellular]：用户已经同意用移动数据下载。
  Future<void> start({bool allowCellular = false}) {
    if (_busy) return _job;
    final c = candidate;
    if (c == null) return Future<void>.value();
    _busy = true;
    final gen = _gen;
    return _job = _pipeline(c, gen, allowCellular).whenComplete(() {
      _busy = false;
    });
  }

  /// 用户在移动数据的确认上点了“取消”。
  void declineCellular() {
    askCellular = false;
    notifyListeners();
  }

  Future<void> _pipeline(AipUpdateInfo c, int gen, bool allowCellular) async {
    try {
      await _maybeLift();
      if (_deferred != null) {
        phase = AipUpdatePhase.later;
        notice = _laterText;
        notifyListeners();
        return;
      }
      notice = null;
      if (await _readyApk(c) == null) {
        final conn = await _telemetry.netTypeNow();
        if (conn == 'none') {
          phase = AipUpdatePhase.error;
          notice = '没有网络连接，需要联网才能更新。';
          notifyListeners();
          return;
        }
        if (allowCellular) _cellularOk = true;
        if (conn == 'cellular' && !_cellularOk) {
          askCellular = true;
          phase = AipUpdatePhase.available;
          notifyListeners();
          return;
        }
        askCellular = false;
        phase = AipUpdatePhase.downloading;
        notifyListeners();
        if (!await _download(c, gen, conn)) return;
        if (gen != _gen) return;
      }
      await _install(c);
    } on FileSystemException {
      _fail(c, 'UPDATE_SPACE', 'download', '保存安装包失败，请检查手机的存储空间。');
    } catch (_) {
      _fail(c, 'UPDATE_NET', 'download', '更新没有完成，请稍后重试。');
    }
  }

  void _fail(AipUpdateInfo c, String code, String step, String text) {
    _report('failed', {
      'to_code': c.versionCode,
      'code': code,
      'at_step': step,
    });
    phase = AipUpdatePhase.error;
    notice = text;
    notifyListeners();
  }

  /// 下载并校验。成功返回 true（安装包已改名为 .apk）。
  Future<bool> _download(AipUpdateInfo c, int gen, String conn) async {
    final dir = await _platform.updateDir();
    await dir.create(recursive: true);
    final part = _part(dir, c);
    final side = _side(dir, c);
    var offset = await _partLength(c);
    if (offset == 0) {
      await _rm(part);
    }
    final free = await _platform.freeBytes(dir.path);
    if (free != null && free < c.size * 2.5 - offset) {
      _fail(
        c,
        'UPDATE_SPACE',
        'download',
        '存储空间不足：更新需要约 ${sizeLabel((c.size * 2.5).round())} 的可用空间。',
      );
      return false;
    }
    await side.writeAsString(c.sha256);
    received = offset;
    // 切到后台又回来的续传不重复报；重新点“下载”、换了一次运行的续传才报
    if (!_quietStart) {
      _report('download_start', {
        'to_code': c.versionCode,
        // 协议只定义了 wifi / cellular 两种；VPN 等说不清的情况不带这个字段
        if (conn == 'wifi' || conn == 'ethernet') 'conn': 'wifi',
        if (conn == 'cellular') 'conn': 'cellular',
        'resumed': offset > 0,
      });
    }
    _quietStart = false;
    final sw = Stopwatch()..start();
    var netTries = 0;
    var restarted = false;
    while (offset < c.size) {
      if (gen != _gen) return false;
      final r = await _fetch(c, part, offset, gen);
      final have = await part.exists() ? await part.length() : 0;
      switch (r.kind) {
        case _Fetch.cancelled:
          _downloadMs += sw.elapsedMilliseconds;
          return false;
        case _Fetch.done:
          offset = have;
          if (offset < c.size) {
            // 服务器说发完了，但字节数不够
            return _reject(c, 'UPDATE_SIZE', 'verify');
          }
        case _Fetch.badSize:
          return _reject(c, 'UPDATE_SIZE', 'verify');
        case _Fetch.restart:
          if (restarted) {
            await _dropFiles(c);
            _fail(c, 'UPDATE_HTTP_416', 'download', '下载没有完成，请稍后重试。');
            return false;
          }
          restarted = true;
          await _rm(part);
          offset = 0;
          received = 0;
        case _Fetch.rejected:
          // 平台不让下：丢掉已下载的部分，等下一次检查更新之后再来
          _report('failed', {
            'to_code': c.versionCode,
            'code': 'UPDATE_HTTP_${r.status}',
            'at_step': 'download',
          });
          await _defer(c, retryAfterS: r.retryAfterS);
          return false;
        case _Fetch.http:
          _fail(c, 'UPDATE_HTTP_${r.status}', 'download', '下载没有完成，请稍后重试。');
          return false;
        case _Fetch.net:
          if (have > offset) netTries = 0;
          offset = have;
          received = have;
          if (netTries >= retryDelays.length) {
            _fail(c, 'UPDATE_NET', 'download', '网络中断，下载没有完成。已下载的部分会保留，可以稍后重试。');
            return false;
          }
          await Future<void>.delayed(retryDelays[netTries]);
          netTries++;
      }
    }
    if (gen != _gen) return false;
    _downloadMs += sw.elapsedMilliseconds;

    phase = AipUpdatePhase.verifying;
    notifyListeners();
    if (await part.length() != c.size) {
      return _reject(c, 'UPDATE_SIZE', 'verify');
    }
    final digest = await sha256.bind(part.openRead()).first;
    if (gen != _gen) return false;
    if (digest.toString() != c.sha256) {
      return _reject(c, 'UPDATE_HASH', 'verify');
    }
    final apk = _apk(dir, c);
    await _rm(apk);
    await part.rename(apk.path);
    await _rm(side);
    received = c.size;
    _report('download_done', {
      'to_code': c.versionCode,
      'ms': _downloadMs,
      'bytes': c.size,
    });
    _downloadMs = 0;
    return true;
  }

  /// 安装包不对（大小或校验值对不上）：删掉，不安装，下次检查再来。
  Future<bool> _reject(AipUpdateInfo c, String code, String step) async {
    _report('failed', {
      'to_code': c.versionCode,
      'code': code,
      'at_step': step,
    });
    await _defer(c, text: '下载的安装包校验没有通过，已删除。稍后会自动再试。');
    return false;
  }

  /// 发一次下载请求，把收到的内容写进 [part]。[offset] 大于 0 时续传。
  Future<_FetchResult> _fetch(
    AipUpdateInfo c,
    File part,
    int offset,
    int gen,
  ) async {
    final base = Uri.parse(origin);
    var uri = Uri.parse('$origin${c.url}');
    http.StreamedResponse res;
    var hops = 0;
    while (true) {
      final req = http.Request('GET', uri)
        ..followRedirects = false
        ..headers['Accept-Encoding'] = 'identity';
      // 续传只用规范写法（协议 8.3）；从头下载不带 Range
      if (offset > 0) req.headers['Range'] = 'bytes=$offset-';
      try {
        res = await _client.send(req).timeout(connectTimeout);
      } catch (_) {
        return const _FetchResult(_Fetch.net);
      }
      final s = res.statusCode;
      if (s == 301 || s == 302 || s == 303 || s == 307 || s == 308) {
        unawaited(res.stream.listen((_) {}).cancel());
        final loc = res.headers['location'];
        final next = loc == null ? null : uri.resolve(loc);
        // 只跟到同一个站点；别的域名一律拒绝
        if (next == null ||
            next.scheme != base.scheme ||
            next.host != base.host ||
            next.port != base.port ||
            ++hops > 3) {
          return _FetchResult(_Fetch.http, status: s);
        }
        uri = next;
        continue;
      }
      break;
    }
    if (gen != _gen) {
      unawaited(res.stream.listen((_) {}).cancel());
      return const _FetchResult(_Fetch.cancelled);
    }
    final status = res.statusCode;
    if (status == 429 || status == 404) {
      var wait = 0;
      final header = int.tryParse(res.headers['retry-after'] ?? '');
      if (header != null && header > wait) wait = header;
      try {
        final body = await http.Response.fromStream(
          res,
        ).timeout(const Duration(seconds: 5));
        final j = jsonDecode(utf8.decode(body.bodyBytes));
        final v = j is Map ? j['retry_after_s'] : null;
        if (v is int && v > wait) wait = v;
      } catch (_) {}
      return _FetchResult(_Fetch.rejected, status: status, retryAfterS: wait);
    }
    if (status == 416) {
      unawaited(res.stream.listen((_) {}).cancel());
      return const _FetchResult(_Fetch.restart);
    }
    if (status != 200 && status != 206) {
      unawaited(res.stream.listen((_) {}).cancel());
      return _FetchResult(_Fetch.http, status: status);
    }
    var append = false;
    if (status == 206) {
      final m = RegExp(
        r'^bytes (\d+)-(\d+)/(\d+|\*)$',
      ).firstMatch(res.headers['content-range'] ?? '');
      if (offset == 0 || m == null || int.parse(m.group(1)!) != offset) {
        unawaited(res.stream.listen((_) {}).cancel());
        return const _FetchResult(_Fetch.restart);
      }
      if (m.group(3) != '*' && int.parse(m.group(3)!) != c.size) {
        unawaited(res.stream.listen((_) {}).cancel());
        return const _FetchResult(_Fetch.badSize);
      }
      append = true;
    }
    // 200：服务器从头发（不管我们有没有带 Range），从头写
    final raf = await part.open(
      mode: append ? FileMode.append : FileMode.write,
    );
    var got = append ? offset : 0;
    received = got;
    var lastNotified = got;
    final done = Completer<_FetchResult>();
    Future<void> writes = Future<void>.value();
    late final StreamSubscription<List<int>> sub;
    void finish(_FetchResult r) {
      if (done.isCompleted) return;
      done.complete(r);
      unawaited(sub.cancel());
    }

    sub = res.stream
        .timeout(stallTimeout)
        .listen(
          (chunk) {
            if (done.isCompleted) return;
            got += chunk.length;
            if (got > c.size) {
              finish(const _FetchResult(_Fetch.badSize));
              return;
            }
            sub.pause();
            writes = writes
                .then((_) => raf.writeFrom(chunk))
                .then(
                  (_) {
                    received = got;
                    if (got - lastNotified >= c.size ~/ 200 || got == c.size) {
                      lastNotified = got;
                      notifyListeners();
                    }
                    if (!done.isCompleted) sub.resume();
                  },
                  onError: (Object _) {
                    finish(const _FetchResult(_Fetch.net));
                  },
                );
          },
          onError: (Object _) => finish(const _FetchResult(_Fetch.net)),
          onDone: () => finish(const _FetchResult(_Fetch.done)),
          cancelOnError: true,
        );
    _cancelFetch = () => finish(const _FetchResult(_Fetch.cancelled));
    final result = await done.future;
    _cancelFetch = null;
    try {
      await writes;
    } catch (_) {}
    try {
      await raf.close();
    } catch (_) {}
    return result;
  }

  Future<void> _install(AipUpdateInfo c) async {
    final apk = await _readyApk(c);
    if (apk == null) {
      phase = AipUpdatePhase.available;
      notifyListeners();
      return;
    }
    bool can;
    try {
      can = await _platform.canInstall();
    } catch (_) {
      can = true;
    }
    if (!can) {
      neededUnknownSources = true;
      phase = AipUpdatePhase.needPermission;
      notifyListeners();
      return;
    }
    // 先记下“交给安装器了”：装成功时旧进程会被系统杀掉，只能下次启动再判断
    _pending = {
      'to_code': c.versionCode,
      'from_code': currentVersionCode,
      'at_ms': _ms,
    };
    await _save();
    _report('install_prompt', {
      'to_code': c.versionCode,
      'unknown_sources': neededUnknownSources,
    });
    phase = AipUpdatePhase.installing;
    notice = null;
    notifyListeners();
    try {
      await _platform.install(apk.path);
    } catch (_) {
      handleInstallResult(1, null);
    }
  }

  /// 用户在“允许安装未知应用”的说明页上点“去设置”。
  Future<void> openInstallSettings() async {
    _wentToSettings = true;
    try {
      await _platform.openInstallSettings();
    } catch (_) {}
  }

  /// 系统安装器报告的结果。成功通常收不到（旧进程已被杀）；这里主要接失败和取消。
  @visibleForTesting
  void handleInstallResult(int status, String? message) {
    if (status == 0 || status == -1) return;
    // 只认“交给安装器之后”的结果；没有在等的安装就不理会
    final to = _pending?['to_code'];
    if (to == null) return;
    final c = candidate;
    final code = switch (status) {
      2 => 'UPDATE_BLOCKED',
      3 => 'UPDATE_CANCELLED',
      5 || 7 => 'UPDATE_SIGNATURE',
      _ => 'UPDATE_INSTALL_$status',
    };
    _pending = null;
    _track(_save());
    _report('failed', {'to_code': to, 'code': code, 'at_step': 'install'});
    if (c == null) return;
    if (status == 4 || status == 5 || status == 7) {
      // 安装包本身不对：删掉，等平台换包
      _track(_defer(c, text: '这个安装包装不上（与已安装的版本不匹配），已删除。请等待下一次更新。'));
      return;
    }
    phase = AipUpdatePhase.ready;
    notice = switch (status) {
      3 => '已取消安装。',
      2 => '安装被系统或手机管家拦截了。请在拦截提示里选择允许，或暂时关闭“纯净模式”一类的开关后再试。',
      6 => '存储空间不足，安装没有完成。',
      _ => '安装没有完成，可以再试一次。',
    };
    notifyListeners();
  }

  // ---------- 前后台 ----------

  /// 应用切到后台：停下载（已下载的部分留着），回来再续。
  void onPaused() {
    _foreground = false;
    if (phase == AipUpdatePhase.downloading && _busy) {
      _pausedDownload = true;
      _gen++;
      _cancelFetch?.call();
    }
  }

  Future<void> onResumed() async {
    _foreground = true;
    if (_pausedDownload) {
      _pausedDownload = false;
      try {
        await _job;
      } catch (_) {}
      if (candidate != null && phase == AipUpdatePhase.downloading) {
        _quietStart = true;
        await start(allowCellular: _cellularOk);
      }
      return;
    }
    if (phase == AipUpdatePhase.needPermission && _wentToSettings) {
      _wentToSettings = false;
      bool can;
      try {
        can = await _platform.canInstall();
      } catch (_) {
        can = false;
      }
      final c = candidate;
      if (can) {
        await start();
      } else if (c != null) {
        _report('failed', {
          'to_code': c.versionCode,
          'code': 'UPDATE_NO_PERMISSION',
          'at_step': 'install',
        });
        notice = '还没有允许“安装未知应用”，暂时无法安装。';
        notifyListeners();
      }
      return;
    }
    await _maybeLift();
  }
}
