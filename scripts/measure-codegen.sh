#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
set -eu
cd "$(dirname "$0")/.."
mode=all
if [ "${1-}" = --policy ]; then
  mode=policy
  shift
fi
if [ "$#" -eq 0 ]; then
  sh scripts/fixture.sh
  set -- zig-out/integer.elf
fi
if [ "$mode" = all ]; then
  sh scripts/engine.sh a64-precompile -Dunoarm-optimize=false --prefix zig-out/codegen/baseline
  sh scripts/engine.sh a64-precompile -Dunoarm-compact=true --prefix zig-out/codegen/compact
fi
sh scripts/engine.sh a64-precompile -Dunoarm-ir=false --prefix zig-out/codegen/opt
sh scripts/engine.sh a64-precompile --prefix zig-out/codegen/proven
sh scripts/engine.sh a64-precompile -Dunoarm-ir=true --prefix zig-out/codegen/ir
sh scripts/engine.sh a64-precompile -Dunoarm-selective=true --prefix zig-out/codegen/selective
if [ "$mode" = policy ]; then set -- --policy "$@"; fi
exec node examples/measure-codegen.mjs "$@"
