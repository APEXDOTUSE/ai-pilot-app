# 登录后闪退的根因：Dart AOT 编译器把“读 null 的字段”提到了循环外

状态：已定位、已修（0.1.5）。本文同时是以后报给 Dart 上游用的材料，最小复现在
`docs/aot-null-load-repro/`。

## 1. 现象

- 0.1.1（2026-11-25 15:03）和 0.1.3 联调包（2026-11-26 09:27）在 Pixel 4 XL（Android 13）上，
  登录成功后进主界面的过程中进程直接消失，SIGSEGV。
- 崩在 Dart 的新生代内存回收线程（DartWorker）：
  `ScavengerVisitor::ScavengeObject` ← `StackFrame::VisitObjectPointers` ←
  `UntaggedSuspendState::VisitSuspendStatePointers`。
- 两次崩溃里，被当成对象指针的坏值都是 `0x74000004cf`（堆基址 + 0x4cf，0x4cf = 1231）。
- 已登录状态下正常启动几乎不崩；自检（假网关）跑了多轮都没崩。

## 2. 根因

出问题的是上游 Kelivo 自带的启动代码（`lib/main.dart`，“恢复备份检查”那一段），简化后：

```dart
final restoreProgress = await RestoreStartupGate.hasPendingWork(...)
    ? ValueNotifier<RestoreStartupProgress>(...)
    : null;                                   // 平时是 null
...
while (true) {
  try {
    businessLease ??= await RestoreBusinessLease.acquire(...);   // ← 在这里挂起
    restoreOutcome = await RestoreStartupGate.recoverAndRequireBusinessReady(
      onStage: restoreProgress == null ? null : (stage) => restoreProgress.value = ...,
      ...
    );
    break;
  } catch (error, stackTrace) {
    ...
    if (restoreProgress != null) {
      restoreProgress.value = (...);          // ← 循环里唯一直接用到 restoreProgress 字段的地方
    }
  }
}
```

`restoreProgress.value = ...` 这个泛型 setter 被内联进来后，需要读 `restoreProgress` 的“类型参数”字段
（在 arm64 压缩指针下位于对象偏移 0x24）。这个字段不可变，编译器的 **LICM（循环不变量外提）**
把这次读取提到了循环开始之前——但那里没有判空，`restoreProgress` 可能是 null。

于是 `restoreProgress == null` 时，程序从 “null 对象地址 + 0x24” 读了 4 个字节。null 后面紧挨着的是
`true` 对象，偏移 0x24 正好落在 `true` 的对象头里存哈希值的那一半，值是 **1231**（Dart 里
`true.hashCode`）。编译器把它当成压缩指针解压（加上堆基址），存进了栈帧里一个“存放对象指针”的槽位。

接着 `await RestoreBusinessLease.acquire(...)` 把函数挂起，栈帧被拷到堆上（SuspendState）。
挂起的这几毫秒里如果发生一次新生代回收，回收器按栈图扫描这个槽位，把 `0x74000004cf` 当对象去读，
读到不可访问的内存，进程崩溃。

### 为什么“登录后”才崩

这段代码在进主界面之前执行。已登录时它在进程刚启动时执行，那几毫秒内几乎不会碰上回收；
登录后才执行时，进程已经运行了一阵，登录页、网络请求、转场动画都在产生垃圾，碰上回收的概率大得多。
它与登录数据无关（负责人的用户 / 密钥 / 分组编号都不是 1231）。上游 Kelivo 原版也有这段代码，
只是它总在进程刚启动时执行，所以很少暴露。

## 3. 证据

1. **tombstone**（`adb bugreport` 里的 `/data/tombstones`）：两次崩溃的 SuspendState 里，
   挂起点的返回地址都落在这个函数的 `businessLease ??= await ...acquire(...)` 之后；
   坏值都在栈帧从栈顶数第 11 个槽位（0.1.1：帧大小 0x198；0.1.3 联调包：0x180）。
2. **反汇编发布包**（0.1.1 的 libapp.so，偏移 0x1bfe5c4 起）：

   ```
   1bfe590: cmp  w1, w22            ; restoreProgress == null ?
   1bfe594: b.eq 0x1bfe5c4          ; 是 null → 直接跳到下面
   ...                              ; （不是 null 时显示进度页）
   1bfe5c4: ldr  x0, [x29, #-0x138] ; x0 = restoreProgress（可能是 null）
   1bfe5cc: ldur w2, [x0, #0x23]    ; 读它偏移 0x24 的字段 —— 没有判空
   1bfe5d0: add  x2, x2, x28, lsl #32
   1bfe5d8: str  x2, [x29, #-0x148] ; 存进栈帧
   ...                              ; 循环开始
   1bfe634: bl   RestoreBusinessLease.acquire
   1bfe644: bl   <await>
   1bfe648: ...                     ; ← tombstone 里记录的返回地址
   ```

   槽位 `fp-0x148` = 栈顶 + 0x50，正是 tombstone 里装着 `0x74000004cf` 的那个。
3. **符号化**：同一提交带 `--split-debug-info` 重新构建，上述地址对应
   `main.<anonymous closure>`，`lib/main.dart:352`（0.1.2 起这段代码在 `_aipStartApp` 里）。
4. **可重现的编译结果**：用 Flutter 自带的 gen_snapshot 手工编译 0.1.1 的 `app.dill`
   （`--deterministic --snapshot_kind=app-aot-elf --strip`），得到的 libapp.so 与发布包逐字节相同。
5. **最小复现**（`docs/aot-null-load-repro/`，三十多行）编译出同样的指令序列。

## 4. 修复（两层）

1. **源码**（`lib/main.dart` 的 `_aipStartApp`）：`restoreProgress` 改成始终是一个真实对象，
   用单独的布尔值 `hasPendingRestore` 决定要不要显示进度。被外提的读取不再可能落在 null 上。
   行为不变。**不要改回可空写法。**
2. **全工程兜底**（`android/gradle.properties`）：
   `extra-gen-snapshot-options=--compiler-passes=-LICM`，编译时关掉 LICM。
   别处的循环（上游代码、依赖库）理论上也可能出现同样的外提，逐个排查不现实。
   代价：个别密集循环略慢（libapp 反而小 65KB），聊天类 App 感知不到。
   构建脚本（`aip-scratch/build.sh`）会核对这个参数确实生效。

升级 Flutter 时：先用 `docs/aot-null-load-repro/build_arm64.sh` 看新版本是否还有这个问题；
没有了再考虑去掉第 2 层。

## 5. 各版本情况

用 `docs/aot-null-load-repro/build_arm64.sh` 实测（Android arm64 的 gen_snapshot）：

| Flutter | Dart | 默认参数 | 加 `--compiler-passes=-LICM` |
| --- | --- | --- | --- |
| 3.44.9 | 3.12.2 | 有问题 | — |
| 3.47.6（现用） | 3.13.5 | 有问题 | 正常 |
| 3.47.9 | 3.13.7 | 有问题 | — |

只关 CSE（`--compiler-passes=-CSE`）不解决。所以“换 Flutter 版本”不能绕开，不换。

## 6. 验证

- 反汇编核对（电脑上，不依赖手机）：修之前的构建里那次读取没有判空；只加编译参数的构建里，
  同一段代码的读取回到了 `restoreProgress != null` 判断之后；改了源码的构建里对象不再可能为 null。
  核对工具：`aip-scratch/icontool/check_fn.py <apk> <符号文件> _aipStartApp`。
- 真机压力自检（假网关自动登录 + 每 2 毫秒制造约 1MB 垃圾，包名 `cc.claudegpt.aipilot.stress`）：
  结果见 PROGRESS.md。

## 7. 以后遇到类似崩溃怎么查

1. `adb bugreport` 取 `/data/tombstones/tombstone_NN`（比 logcat 多“寄存器附近的内存”）。
2. 崩溃栈里有 `VisitSuspendStatePointers` 时，x3 指向 SuspendState 对象 + 0x20：
   对象 + 0x08 是帧大小，+0x10 是挂起点的返回地址，+0x28 起是栈帧内容；x2 是出问题的槽位。
3. 返回地址减去 libapp.so 可执行段的起始地址、加上该段的文件偏移，就是 libapp.so 里的偏移。
   用 capstone 反汇编（`aip-scratch/icontool/dis.py`）；要函数名和行号，就用同一提交加
   `--split-debug-info` 重建一次，按指令字节在新旧两个 libapp.so 之间对应位置，再用 llvm-symbolizer。
4. 发布包没有留符号。今后每个发布版本的 `app.dill`（`.dart_tool/flutter_build/<hash>/app.dill`）
   值得留一份：有它就能随时重新生成带符号的同一份代码。

## 8. Summary for an upstream report (English)

**Title:** AOT: LICM hoists a LoadField (type arguments) out of a loop past the null check of a
nullable receiver; the junk value is kept in a GC-visible spill slot and crashes the scavenger
when the function is suspended at an `await` (arm64, compressed pointers)

**Versions:** Dart 3.12.2, 3.13.5, 3.13.7 (Flutter 3.44.9 / 3.47.6 / 3.47.9), `gen_snapshot` for
Android arm64, product mode.

**What happens:** In

```dart
final progress = await cond() ? Notifier<Progress>(...) : null;
while (true) {
  try {
    lease ??= await acquire();
    ...
    break;
  } catch (e) {
    if (progress != null) progress.value = (...);   // generic setter, inlined
  }
}
```

the inlined setter needs the receiver's type arguments. That load is immutable and loop-invariant,
and LICM moves it into the loop pre-header, where `progress` has not been null-checked:

```
cmpw r2, nr                 ; progress == null ?
beq  L                      ; null -> L
...
L: ldr  r1, [fp, #-128]     ; progress (may be null)
   ldrw r2, [r1, #35]       ; load type arguments from null + 0x24
   add  r2, r2, mask lsl #32
   str  r2, [fp, #-160]     ; kept in a slot the stack map reports as tagged
   ...                      ; loop header, then `await acquire()`
```

With compressed pointers on arm64, `null + 0x24` is the identity-hash half of the header of the
`true` object (1231), so the slot holds `heap_base + 0x4cf`, which looks like a new-space pointer.
If a scavenge runs while the function is suspended at the `await`, it crashes in
`ScavengerVisitor::ScavengeObject` ← `StackFrame::VisitObjectPointers` ←
`UntaggedSuspendState::VisitSuspendStatePointers` (SIGSEGV, SEGV_ACCERR).

**Reproduction:** `docs/aot-null-load-repro/aot_null_load_repro.dart` and `build_arm64.sh`
(prints the optimized code of `startup` and whether the load is behind the null check).
The generated code shows the bug on all three versions; the runtime crash was observed in a
Flutter app on a Pixel 4 XL (Android 13), twice, with the same bogus value in the same frame slot.
The standalone reproduction itself has not been run on a device.

**Workaround:** `--compiler-passes=-LICM` (the load stays behind the null check), or make the
receiver non-nullable.
