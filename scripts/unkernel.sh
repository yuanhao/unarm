#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
# Build a matching UP/SMP pair. Do not fetch, edit, or run the kernel checkout.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd -P)
out="$root/zig-out"
compiler=
multicore=false
if [ "$#" -eq 2 ] && [ "$2" = --control ]; then
  compiler=-Dunoarm-ir=false
  out="$out/integer-control"
elif [ "$#" -eq 2 ] && [ "$2" = --ir ]; then
  compiler=-Dunoarm-ir=true
  out="$out/ir"
elif [ "$#" -eq 2 ] && [ "$2" = --selective ]; then
  compiler=-Dunoarm-selective=true
  out="$out/selective"
elif [ "$#" -eq 2 ] && [ "$2" = --multicore ]; then
  compiler=-Dunoarm-selective=true
  multicore=true
  out="$out/multicore"
elif [ "$#" -ne 1 ]; then
  echo 'usage: sh scripts/unkernel.sh /path/to/unkernel [--control|--ir|--selective|--multicore]' >&2
  exit 2
fi
kernel=$(CDPATH= cd -- "$1" && pwd -P)
cd "$root"
set --
if [ -n "$compiler" ]; then set -- "$compiler"; fi
if ! cmp -s include/kw_emu.h "$kernel/include/kw_emu.h"; then
  echo 'CPU interface does not match. Compare both include/kw_emu.h files before linking.' >&2
  exit 1
fi
for target in up smp; do
  atomics=false
  share=false
  if [ "$target" = smp ]; then
    atomics=true
    share=$multicore
  fi
  sh scripts/engine.sh cpu -Dkwemu-jit=true -Dkwemu-interactive=true -Dkwemu-atomics="$atomics" "$@" -Dunoarm-multicore="$share" --prefix "$out/$target"
  test -s "$out/$target/lib/libkwemu.a"
done
printf 'KWEMU=%s\nKWEMU_SMP=%s\n' "$out/up/lib/libkwemu.a" "$out/smp/lib/libkwemu.a"
