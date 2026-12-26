#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
set -eu
cd "$(dirname "$0")/.."
mkdir -p zig-out
for layout in spread conflict
do
  case $layout in
    spread) gap=65536 ;;
    conflict) gap=1048576 ;;
  esac
  sed "s/@GAP@/$gap/g" examples/translations.ld.in > "zig-out/translations-$layout.ld"
  zig cc -target aarch64-linux-musl -nostdlib -static -s \
    -Wl,-T,"zig-out/translations-$layout.ld" \
    examples/translations.S -o "zig-out/translations-$layout.elf"
done
exec node examples/measure-translations.mjs "$@"
