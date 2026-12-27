#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
set -eu
cd "$(dirname "$0")/.."
mkdir -p zig-out
for name in countdown sum integer predicates; do
    zig cc -target aarch64-linux-musl -nostdlib -static -Wl,-e,_start -s "examples/$name.S" -o "zig-out/$name.elf"
done
