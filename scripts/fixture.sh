#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
set -eu
cd "$(dirname "$0")/.."
mkdir -p zig-out
zig cc -target aarch64-linux-musl -nostdlib -static -Wl,-e,_start -s examples/sum.S -o zig-out/sum.elf
zig cc -target aarch64-linux-musl -nostdlib -static -Wl,-e,_start -s examples/integer.S -o zig-out/integer.elf
zig cc -target aarch64-linux-musl -nostdlib -static -Wl,-e,_start -s examples/predicates.S -o zig-out/predicates.elf
