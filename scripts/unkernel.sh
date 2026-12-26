#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
# Build a matching UP/SMP pair. Do not fetch, edit, or run the kernel checkout.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd -P)
out="$root/zig-out"
ir=false
if [ "$#" -eq 2 ] && [ "$2" = --ir ]; then
  ir=true
  out="$out/ir"
elif [ "$#" -ne 1 ]; then
  echo 'usage: sh scripts/unkernel.sh /path/to/unkernel [--ir]' >&2
  exit 2
fi
kernel=$(CDPATH= cd -- "$1" && pwd -P)
cd "$root"
if ! cmp -s include/kw_emu.h "$kernel/include/kw_emu.h"; then
  echo 'CPU interface does not match. Compare both include/kw_emu.h files before linking.' >&2
  exit 1
fi
for target in up smp; do
  atomics=false
  if [ "$target" = smp ]; then atomics=true; fi
  sh scripts/engine.sh cpu -Dkwemu-jit=true -Dkwemu-interactive=true -Dkwemu-atomics="$atomics" -Dunoarm-ir="$ir" --prefix "$out/$target"
  test -s "$out/$target/lib/libkwemu.a"
done
printf 'KWEMU=%s\nKWEMU_SMP=%s\n' "$out/up/lib/libkwemu.a" "$out/smp/lib/libkwemu.a"
