// 仅诊断包使用（--dart-define=AIP_DIAG=true 才生效，正式包里不输出任何东西）：
// 在登录流程的每一步前后往系统日志打一行，用来定位真机上登录后闪退发生在哪一步。
// 只打步骤名、接口路径、HTTP 状态、返回的字节数、条数、编号这类数字；
// **不打任何凭证、密钥、令牌、邮箱、用户名、返回的正文。**
// 查看：adb logcat | grep AIP-DIAG
import 'dart:async';

const bool kAipDiag = bool.fromEnvironment('AIP_DIAG');

int _seq = 0;
final Stopwatch _clock = Stopwatch()..start();

void aipDiag(String step, [Map<String, Object?> numbers = const {}]) {
  if (!kAipDiag) return;
  final extra = numbers.entries.map((e) => '${e.key}=${e.value}').join(' ');
  // ignore: avoid_print
  print('AIP-DIAG ${++_seq} +${_clock.elapsedMilliseconds}ms $step $extra');
}

final List<Object> _keep = <Object>[];

/// 制造内存垃圾的间隔（毫秒）和每次的份量。默认 30ms / 300 份，够让回收比平时频繁；
/// 压力自检用 `--dart-define=AIP_DIAG_PRESSURE_MS=1 --dart-define=AIP_DIAG_PRESSURE_N=3000`，
/// 让新生代回收每隔几毫秒就来一次——“回收恰好落在某个 await 的那几毫秒里”才会暴露的问题
///（见 docs/aot-null-load-crash.md）在这种压力下基本必现。
const int kAipDiagPressureMs = int.fromEnvironment(
  'AIP_DIAG_PRESSURE_MS',
  defaultValue: 30,
);
const int kAipDiagPressureN = int.fromEnvironment(
  'AIP_DIAG_PRESSURE_N',
  defaultValue: 300,
);

/// 诊断包里持续制造内存垃圾，让内存回收频繁发生：闪退是回收时才暴露的，
/// 回收越频繁，闪退离“出问题的那一步”就越近，最后一行日志也就越准。
/// 同时每秒打一行 tick，方便对时间。
void aipDiagStartPressure() {
  if (!kAipDiag) return;
  aipDiag('diag:pressure-on', {
    'ms': kAipDiagPressureMs,
    'n': kAipDiagPressureN,
  });
  Timer.periodic(const Duration(milliseconds: kAipDiagPressureMs), (_) {
    final junk = <List<int>>[];
    for (var i = 0; i < kAipDiagPressureN; i++) {
      junk.add(List<int>.generate(256, (j) => i ^ j));
    }
    _keep.add(junk.sublist(0, 2));
    if (_keep.length > 64) _keep.removeRange(0, 32);
  });
  var n = 0;
  Timer.periodic(
    const Duration(seconds: 1),
    (_) => aipDiag('tick', {'n': ++n}),
  );
}
