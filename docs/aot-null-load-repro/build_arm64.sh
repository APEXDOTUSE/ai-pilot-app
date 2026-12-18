#!/usr/bin/env bash
# Compile the reproduction for Android arm64 with the gen_snapshot that ships
# with Flutter, print the optimized code of `startup`, and report whether the
# load of the field at offset 0x24 is still behind the null check.
#
# Usage:  FLUTTER_ROOT=/path/to/flutter bash build_arm64.sh [extra gen_snapshot flags]
#   e.g.  bash build_arm64.sh --compiler-passes=-LICM
# Needs:  `flutter precache --android` done once (for android-arm64-release/gen_snapshot).
set -e
cd "$(dirname "$0")"
FL="${FLUTTER_ROOT:?set FLUTTER_ROOT to the Flutter SDK directory}"
DS="$FL/bin/cache/dart-sdk"
GS=$(ls "$FL"/bin/cache/artifacts/engine/android-arm64-release/*/gen_snapshot* | head -1)
OUT="${TMPDIR:-/tmp}/aot_null_load_repro"
PLATFORM="$DS/lib/_internal/vm_platform_product.dill"
if command -v cygpath >/dev/null 2>&1; then PLATFORM=$(cygpath -w "$PLATFORM"); fi
"$DS/bin/dartaotruntime" "$DS/bin/snapshots/gen_kernel_aot.dart.snapshot" --aot \
  --platform "$PLATFORM" -Ddart.vm.product=true -o "$OUT.dill" aot_null_load_repro.dart
"$GS" --snapshot_kind=app-aot-elf --elf="$OUT.so" --disassemble-optimized "$@" "$OUT.dill" > "$OUT.dis.txt" 2>&1
n=$(grep -n "Code for optimized function.*_::_startup' (RegularFunction)" "$OUT.dis.txt" | cut -d: -f1)
sed -n "$n,\$p" "$OUT.dis.txt" | awk '/^}/{exit} {print}' > "$OUT.startup.txt"
echo "Dart $(cat "$DS/version"), flags: $*"
for l in $(grep -n "ldrw r[0-9]*, \[r[0-9]*, #35\]" "$OUT.startup.txt" | cut -d: -f1); do
  if sed -n "$((l-3)),$((l-1))p" "$OUT.startup.txt" | grep -q "cmpw r[0-9]*, nr"; then
    echo "  load of field +0x24 at line $l: behind a null check (OK)"
  else
    echo "  load of field +0x24 at line $l: NOT behind a null check (hoisted, BUG)"
    sed -n "$((l-6)),$((l+3))p" "$OUT.startup.txt" | cut -c1-100
  fi
done
echo "full listing: $OUT.startup.txt"
