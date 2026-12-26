#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
set -eu
cd "$(dirname "$0")/.."
mkdir -p zig-out
zig cc -target aarch64-linux-musl -nostdlib -static -Wl,-e,_start \
  examples/trace-warmup.S -o zig-out/trace-warmup.elf
exec node examples/measure-trace-warmup.mjs "$@"
