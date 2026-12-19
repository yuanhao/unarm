#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
# Build a matching UP/SMP pair. Do not fetch, edit, or run the kernel checkout.
set -eu
if [ "$#" -ne 1 ]; then
  echo 'usage: sh scripts/unkernel.sh /path/to/unkernel' >&2
  exit 2
fi
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd -P)
kernel=$(CDPATH= cd -- "$1" && pwd -P)
cd "$root"
if ! cmp -s include/kw_emu.h "$kernel/include/kw_emu.h"; then
  echo 'CPU interface does not match. Compare both include/kw_emu.h files before linking.' >&2
  exit 1
fi
for target in up smp; do
  atomics=false
  if [ "$target" = smp ]; then atomics=true; fi
  sh scripts/engine.sh cpu -Dkwemu-jit=true -Dkwemu-interactive=true -Dkwemu-atomics="$atomics" --prefix "$root/zig-out/$target"
  test -s "$root/zig-out/$target/lib/libkwemu.a"
done
printf 'KWEMU=%s\nKWEMU_SMP=%s\n' "$root/zig-out/up/lib/libkwemu.a" "$root/zig-out/smp/lib/libkwemu.a"
