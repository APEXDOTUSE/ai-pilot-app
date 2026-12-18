// Minimal reproduction of a Dart AOT miscompile (seen with Dart 3.12.2, 3.13.5
// and 3.13.7, target Android arm64 with compressed pointers).
//
// The LICM pass hoists a load of an immutable field (here: the type-arguments
// field of `Notifier<T>`, needed by the inlined generic setter) out of the
// `while (true)` loop in `startup()`, into the loop pre-header. The receiver
// `progress` is nullable there, so when it is null the load reads 4 bytes from
// "null + 0x24". On arm64 with compressed pointers that is the identity-hash
// half of the header of the `true` object, i.e. 1231 (0x4cf). The value is
// decompressed (heap base + 0x4cf) and kept in a spill slot that the stack map
// reports as a tagged pointer. `lease ??= await acquire()` then suspends the
// function; if a scavenge runs while it is suspended, the scavenger follows
// the bogus pointer and the process dies with SIGSEGV in
// ScavengerVisitor::ScavengeObject <- StackFrame::VisitObjectPointers <-
// UntaggedSuspendState::VisitSuspendStatePointers.
//
// Inspect the generated code (no device needed):  see build_arm64.sh
// Run on a desktop VM:  dart compile exe aot_null_load_repro.dart
//   (does not crash there: without compressed pointers the junk read from
//   "null + offset" happens not to look like a new-space pointer.)
import 'dart:async';

typedef Progress = ({int stage, String? detail});

// Same field layout as Flutter's ChangeNotifier / ValueNotifier<T> on arm64
// with compressed pointers: the type-arguments field of Notifier<T> lands at
// offset 0x24.
class Base {
  int _count = 0;
  List<Object?> _listeners = const [];
  int _depth = 0;
  int _removed = 0;

  @pragma('vm:never-inline')
  void notify() {
    _count++;
    _depth += _listeners.length;
    _removed += _depth;
  }
}

class Notifier<T> extends Base {
  Notifier(this._value);
  T _value;

  T get value => _value;
  @pragma('vm:prefer-inline')
  set value(T newValue) {
    if (_value == newValue) return;
    _value = newValue;
    notify();
  }
}

@pragma('vm:never-inline')
Future<bool> hasPendingWork() async => DateTime.now().year < 2000;

@pragma('vm:never-inline')
Future<int> acquire() async {
  // Keep the caller suspended long enough for a few scavenges to happen.
  await Future<void>.delayed(const Duration(milliseconds: 300));
  return 42;
}

@pragma('vm:never-inline')
Future<int> work(
  int lease, {
  void Function(int stage)? onStage,
  void Function(String detail)? onProgress,
}) async {
  onStage?.call(1);
  onProgress?.call('x');
  if (DateTime.now().year < 2000) throw StateError('never');
  return lease + 1;
}

@pragma('vm:never-inline')
Future<int> startup() async {
  int? lease;
  late final int outcome;
  final progress = await hasPendingWork()
      ? Notifier<Progress>((stage: 0, detail: null))
      : null;
  if (progress != null) {
    print('progress shown');
  }
  while (true) {
    try {
      lease ??= await acquire(); // <- suspended here while `progress` is null
      outcome = await work(
        lease,
        onStage: progress == null
            ? null
            : (stage) => progress.value = (stage: stage, detail: null),
        onProgress: progress == null
            ? null
            : (detail) =>
                  progress.value = (stage: progress.value.stage, detail: detail),
      );
      break;
    } catch (error) {
      print('retry after $error');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (progress != null) {
        progress.value = (stage: 0, detail: null);
        print('progress shown again');
      }
    }
  }
  return outcome;
}

final List<Object> _keep = <Object>[];

void main() async {
  // Allocation pressure: make new-space collections frequent.
  final timer = Timer.periodic(const Duration(milliseconds: 1), (_) {
    final junk = <List<int>>[];
    for (var i = 0; i < 2000; i++) {
      junk.add(List<int>.generate(64, (j) => i ^ j));
    }
    _keep.add(junk.sublist(0, 2));
    if (_keep.length > 64) _keep.removeRange(0, 32);
  });
  var total = 0;
  for (var i = 0; i < 20; i++) {
    total += await startup();
  }
  timer.cancel();
  print('done $total');
}
