#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
set -eu
cd "$(dirname "$0")/.."
mkdir -p zig-out
for name in linux-filter linux-probe; do
  zig cc -target aarch64-linux-musl -static -O2 -s "examples/$name.c" -o "zig-out/$name.elf"
done
